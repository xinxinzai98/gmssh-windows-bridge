from contextlib import contextmanager
import errno
import json
import socket
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch

from websockets.sync.server import serve
from gmssh_windows_bridge.file_stream import StreamError
from gmssh_windows_bridge.transfer_worker import Peer
import gmssh_windows_bridge.transfer_worker as worker


class TransferStartupTests(unittest.TestCase):
    @contextmanager
    def scripted_startup(self, outcomes):
        outcomes=iter(outcomes)
        state=SimpleNamespace(now=0.0,attempts=[],contexts=[],value={'url':'http://127.0.0.1:12345/','token':'s'*43})
        def sleep(delay):state.now+=delay
        def connect(_url,**options):
            state.attempts.append(options)
            outcome=next(outcomes)
            if isinstance(outcome,Exception):
                state.now+=options['open_timeout']
                raise outcome
            context=MagicMock()
            context.__enter__.return_value.recv.return_value=json.dumps(outcome)
            state.contexts.append(context)
            return context
        clock=SimpleNamespace(monotonic=lambda:state.now,sleep=sleep)
        with patch.object(worker,'STARTUP_TIMEOUT',.2),patch.object(worker,'time',clock),patch('websockets.sync.client.connect',side_effect=connect):
            yield state

    def server(self, handler, delay=0):
        listener=socket.socket();listener.bind(('127.0.0.1',0))
        port=listener.getsockname()[1];ready=threading.Event();state={}
        def run():
            time.sleep(delay);listener.listen()
            state['server']=serve(handler,sock=listener,compression=None)
            ready.set();state['server'].serve_forever()
        thread=threading.Thread(target=run,daemon=True);thread.start()
        def close():
            ready.wait(3)
            if 'server' in state:state['server'].shutdown()
            listener.close();thread.join(3)
        self.addCleanup(close)
        if not delay:ready.wait(3)
        return {'url':f'http://127.0.0.1:{port}/','token':'s'*43}

    def test_cold_local_listener_waits_before_sending_the_first_operation(self):
        operations=[]
        def handle(ws):
            json.loads(ws.recv());ws.send(json.dumps({'type':'operations_ready'}))
            request=json.loads(ws.recv());operations.append(request['action'])
            ws.send(json.dumps({'id':request['id'],'ok':True,'result':{'protocol':1}}))
            try:ws.recv()
            except Exception:pass
        value=self.server(handle,delay=.25)
        peer=Peer(value)
        try:self.assertEqual(peer.call('peer',{'expected':None}),{'protocol':1})
        finally:peer.close()
        self.assertEqual(operations,['peer'])

    def test_local_authorization_rejection_is_explicit_and_never_retried(self):
        connections=[]
        def handle(ws):
            connections.append(1);ws.recv()
            ws.send(json.dumps({'type':'error','code':'DesktopAccessError'}));ws.close()
        value=self.server(handle)
        with self.assertRaisesRegex(StreamError,'LOCAL_AUTH_FAILED'):Peer(value)
        self.assertEqual(len(connections),1)

    def test_a_lost_write_response_is_classified_without_replaying_the_write(self):
        class Socket:
            def __init__(self):self.sent=[]
            def send(self,value):self.sent.append(value)
            def recv(self,**_):raise TimeoutError('synthetic private detail, must never be shown')
        peer=Peer.__new__(Peer);peer.socket=Socket();peer.id=0
        with self.assertRaisesRegex(StreamError,'OPERATION_TIMEOUT'):
            peer.call('write',{'offset':0,'length':1})
        self.assertEqual(len(peer.socket.sent),1)

    def test_only_the_read_only_peer_probe_waits_for_the_monitoring_connection(self):
        from gmssh_windows_bridge.transfer_worker import transfer
        actions=[]
        def handle(ws):
            ws.recv();ws.send(json.dumps({'type':'operations_ready'}))
            for number in range(3):
                request=json.loads(ws.recv());actions.append(request['action'])
                reply={'id':request['id'],'ok':False,'code':'SSHPoolUnavailable'} if number<2 else {'id':request['id'],'ok':True,'result':{'protocol':1,'peer':'synthetic-pin'}}
                ws.send(json.dumps(reply))
            try:ws.recv()
            except Exception:pass
        value=self.server(handle)
        self.assertEqual(transfer({**value,'kind':'probe'}),{'peer':'synthetic-pin'})
        self.assertEqual(actions,['peer']*3)

    def test_busy_startup_has_a_deadline_and_does_not_send_file_operations(self):
        operations=[]
        def handle(ws):
            request=json.loads(ws.recv());operations.append(set(request))
            ws.send(json.dumps({'type':'error','code':'OperationsUnavailable'}));ws.close()
        value=self.server(handle)
        # Leave enough time for a real Windows handshake; exact deadline cases use the scripted clock.
        budget=2;started=time.monotonic()
        with patch('gmssh_windows_bridge.transfer_worker.STARTUP_TIMEOUT',budget):
            with self.assertRaisesRegex(StreamError,'LOCAL_SERVICE_BUSY'):Peer(value)
        self.assertLess(time.monotonic()-started,budget+1)
        self.assertTrue(operations);self.assertTrue(all(keys=={'token'} for keys in operations))

    def test_busy_reply_survives_a_final_retry_timeout_or_disconnect(self):
        from websockets.exceptions import ConnectionClosed
        busy={'type':'error','code':'OperationsUnavailable'}
        for error in (TimeoutError('synthetic timeout'),ConnectionClosed(None,None),ConnectionResetError(errno.ECONNRESET,'synthetic reset')):
            with self.subTest(error=type(error).__name__),self.scripted_startup([busy,error]) as state:
                with self.assertRaises(StreamError) as caught:Peer(state.value)
                self.assertEqual(caught.exception.code,'LOCAL_SERVICE_BUSY')
                self.assertIs(caught.exception.__cause__,error)
                self.assertAlmostEqual(state.now,.2)
                self.assertEqual(len(state.attempts),2)
                self.assertAlmostEqual(state.attempts[1]['open_timeout'],.1)
                socket=state.contexts[0].__enter__.return_value
                self.assertEqual([json.loads(c.args[0]) for c in socket.send.call_args_list],[{'token':state.value['token']}])
                state.contexts[0].__exit__.assert_called_once_with(None,None,None)

    def test_startup_without_a_busy_reply_keeps_transport_errors(self):
        for error,code in ((TimeoutError('synthetic timeout'),'LOCAL_SERVICE_TIMEOUT'),(ConnectionRefusedError(errno.ECONNREFUSED,'synthetic refused'),'LOCAL_SERVICE_UNAVAILABLE')):
            with self.subTest(code=code),self.scripted_startup([error]) as state:
                with self.assertRaises(StreamError) as caught:Peer(state.value)
                self.assertEqual(caught.exception.code,code)
                self.assertIs(caught.exception.__cause__,error)
                self.assertAlmostEqual(state.now,.2)
                self.assertEqual(len(state.attempts),1)
                self.assertEqual(state.contexts,[])

    def test_busy_startup_can_still_become_ready_before_the_deadline(self):
        with self.scripted_startup([{'type':'error','code':'OperationsUnavailable'},{'type':'operations_ready'}]) as state:
            peer=Peer(state.value)
            try:
                self.assertEqual(peer.id,0)
                self.assertLess(state.now,.2)
                self.assertEqual(len(state.contexts),2)
                for context in state.contexts:
                    self.assertEqual([json.loads(c.args[0]) for c in context.__enter__.return_value.send.call_args_list],[{'token':state.value['token']}])
                state.contexts[0].__exit__.assert_called_once()
                state.contexts[1].__exit__.assert_not_called()
            finally:peer.close()
            state.contexts[1].__exit__.assert_called_once()

    def test_a_busy_reply_does_not_hide_later_auth_or_protocol_rejection(self):
        from websockets.exceptions import InvalidHandshake
        cases=[({'type':'error','code':'DesktopAccessError'},'LOCAL_AUTH_FAILED'),({'type':'error','code':'unsupported'},'PROTOCOL_UNSUPPORTED'),(InvalidHandshake('synthetic handshake rejection'),'PROTOCOL_UNSUPPORTED')]
        for outcome,code in cases:
            with self.subTest(code=code,outcome=type(outcome).__name__),self.scripted_startup([{'type':'error','code':'OperationsUnavailable'},outcome]) as state:
                with self.assertRaises(StreamError) as caught:Peer(state.value)
                self.assertEqual(caught.exception.code,code)
                self.assertEqual(len(state.attempts),2)
                self.assertLessEqual(state.now,.2)
                for context in state.contexts:context.__exit__.assert_called_once()

    def test_error_metadata_is_opt_in_and_never_contains_raw_exception_text(self):
        import errno
        import gmssh_windows_bridge.transfer_worker as worker
        with patch.object(worker,'DIAGNOSTICS',True),patch.object(worker,'CURRENT_STAGE','local-connect'),patch.object(worker,'emit') as emit:
            worker.failure('LOCAL_SERVICE_UNAVAILABLE',ConnectionRefusedError(errno.ECONNREFUSED,'secret-token /private/user/file'))
            value=emit.call_args.kwargs
            self.assertEqual(value['diagnostic']['stage'],'local-connect');self.assertEqual(value['diagnostic']['errno'],errno.ECONNREFUSED)
            self.assertNotIn('secret-token',json.dumps(value));self.assertNotIn('/private/',json.dumps(value))
        with patch.object(worker,'DIAGNOSTICS',False),patch.object(worker,'emit') as emit:
            worker.failure('TRANSFER_IO',ValueError('private detail'))
            self.assertEqual(emit.call_args.kwargs,{'event':'error','code':'TRANSFER_IO'})


if __name__=='__main__':unittest.main()
