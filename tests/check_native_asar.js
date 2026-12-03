// Parse an assembled synthetic ASAR's modules without executing app code.
const fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const files=JSON.parse(fs.readFileSync(0,'utf8'));
if(JSON.parse(files['package.json']).main!=='launcher.cjs')throw Error('launcher entry missing');
const modules=Object.keys(files).filter(name=>name.endsWith('.cjs'));
for(const name of modules){
  new vm.Script(files[name],{filename:name});
  for(const match of files[name].matchAll(/require\s*\(\s*(['"])(\.[^'"]+)\1\s*\)/g)){
    const target=path.posix.normalize(path.posix.join(path.posix.dirname(name),match[2]));
    if(!Object.hasOwn(files,target))throw Error(name+' requires missing '+target);
  }
}
process.stdout.write(JSON.stringify({parsedModules:modules.length,relativeRequiresResolved:true}));
