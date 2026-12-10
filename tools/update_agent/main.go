package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"time"
)

func run(args []string) error {
	if len(args) < 1 {
		return errors.New("UPDATE_NOT_CONFIGURED")
	}
	flags := flag.NewFlagSet("gmssh-update-prepare", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	cache := flags.String("cache", "", "")
	policyFile := flags.String("policy", "", "")
	feed := flags.String("manifest-url", "", "")
	target := flags.String("target", "", "")
	if flags.Parse(args[1:]) != nil || flags.NArg() != 0 {
		return errInvalid
	}
	if args[0] == "development-status" {
		if *target == "" || *cache != "" || *policyFile != "" || *feed != "" {
			return errInvalid
		}
		result, err := developmentStatus(*target)
		if err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(result)
	}
	if args[0] == "recover-development" {
		if *target == "" || *cache != "" || *policyFile != "" || *feed != "" {
			return errInvalid
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		result, err := recoverDevelopment(ctx, *target, newSupervisedRuntime(os.Stdin, os.Stdout), nil)
		if err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(result)
	}
	if *cache == "" || *policyFile == "" {
		return errInvalid
	}
	file, err := os.Open(*policyFile)
	if err != nil {
		return errUntrusted
	}
	raw, err := io.ReadAll(io.LimitReader(file, maxManifest+1))
	file.Close()
	if err != nil || len(raw) > maxManifest {
		return errUntrusted
	}
	var p Policy
	if strictJSON(raw, &p) != nil {
		return errUntrusted
	}
	if err = p.validate(); err != nil {
		return err
	}
	var result Status
	switch args[0] {
	case "prepare":
		if *feed == "" || *target != "" {
			return errInvalid
		}
		parent, stop := signal.NotifyContext(context.Background(), os.Interrupt)
		defer stop()
		ctx, cancel := context.WithTimeout(parent, 10*time.Minute)
		defer cancel()
		result, err = prepare(ctx, *cache, *feed, p, nil, time.Now(), nil)
	case "status":
		if *feed != "" || *target != "" {
			return errInvalid
		}
		result, err = status(*cache, p, time.Now())
	case "verify-prepared":
		if *feed != "" || *target != "" {
			return errInvalid
		}
		verified, e := inspectPrepared(*cache, p, time.Now())
		if e != nil {
			return e
		}
		return json.NewEncoder(os.Stdout).Encode(verified)
	case "switch-development":
		if *feed != "" || *target == "" {
			return errInvalid
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		result, err = switchDevelopment(ctx, *target, *cache, p, newSupervisedRuntime(os.Stdin, os.Stdout), time.Now(), nil)
	default:
		return errInvalid
	}
	if err != nil {
		if result.Phase != "" {
			_ = json.NewEncoder(os.Stdout).Encode(result)
		}
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(result)
}
func main() {
	if err := run(os.Args[1:]); err != nil {
		code := "UPDATE_PREPARE_FAILED"
		for _, known := range []error{errInvalid, errUntrusted, errIncompatible, errReplay, errDeferred, errLease} {
			if errors.Is(err, known) {
				code = known.Error()
			}
		}
		for _, known := range []string{"UPDATE_BUSY", "UPDATE_NOT_CONFIGURED", "UPDATE_EXPIRED", "UPDATE_RECOVERY_REQUIRED"} {
			if err.Error() == known {
				code = known
			}
		}
		if errors.Is(err, context.Canceled) {
			code = "UPDATE_CANCELLED"
		}
		if errors.Is(err, context.DeadlineExceeded) {
			code = "UPDATE_TIMEOUT"
		}
		fmt.Fprintln(os.Stderr, code)
		os.Exit(1)
	}
}
