///|
/// The platform boundary. Test decisions and fixture handling live in MoonBit.
extern "js" fn invoke(
  exe : String,
  argv : FixedArray[String],
  cwd : String,
) -> FixedArray[String] =
  #| (exe,args,cwd)=>{
  #|  const r=process.getBuiltinModule('child_process').spawnSync(
  #|    exe==='node'?process.execPath:exe,args,
  #|    {cwd,encoding:'utf8',timeout:120000,maxBuffer:64*1024*1024,windowsHide:true});
  #|  return [String(r.status),r.stdout||'',r.error?String(r.error):r.stderr||''];
  #| }

///|
extern "js" fn temp_root() -> String =
  #| ()=>process.getBuiltinModule('fs').realpathSync.native(process.getBuiltinModule('fs').mkdtempSync(process.getBuiltinModule('path').join(process.getBuiltinModule('os').tmpdir(),'spf-复验 '))).replaceAll('\\','/')

///|
extern "js" fn clean_temp(root : String) -> Unit =
  #| root=>{
  #|  const path=process.getBuiltinModule('path'), os=process.getBuiltinModule('os');
  #|  if(path.dirname(path.resolve(root))!==process.getBuiltinModule('fs').realpathSync.native(os.tmpdir())||!path.basename(root).startsWith('spf-复验 '))throw Error('not a test workspace');
  #|  process.getBuiltinModule('fs').rmSync(root,{recursive:true,force:true,maxRetries:3});
  #| }

///|
extern "js" fn load_bytes(file : String) -> Bytes =
  #| file=>new Uint8Array(process.getBuiltinModule('fs').readFileSync(file))

///|
extern "js" fn make_dir(path : String) -> Unit =
  #| path=>{process.getBuiltinModule("fs").mkdirSync(path,{recursive:true})}

///|
extern "js" fn write_bytes(path : String, bytes : Bytes) -> Unit =
  #| (p,v)=>{
  #|  const fs=process.getBuiltinModule('fs');
  #|  fs.mkdirSync(process.getBuiltinModule('path').dirname(p),{recursive:true});
  #|  fs.writeFileSync(p,v)
  #| }

///|
extern "js" fn link_to(
  path : String,
  target : String,
  directory : Bool,
) -> Bool =
  #| (path,target,dir)=>{
  #|  const fs=process.getBuiltinModule("fs");
  #|  try{fs.mkdirSync(process.getBuiltinModule("path").dirname(path),{recursive:true});
  #|   fs.symlinkSync(target,path,dir?'dir':'file');return true
  #|  }catch(e){if(e.code==='EPERM'&&process.platform==='win32')return false;throw e}
  #| }

///|
extern "js" fn exists(path : String) -> Bool =
  #| path=>process.getBuiltinModule('fs').existsSync(path)

///|
extern "js" fn hash(bytes : Bytes) -> String =
  #| bytes=>process.getBuiltinModule('crypto').createHash('sha256').update(bytes).digest('hex')

///|
extern "js" fn base64(text : String) -> Bytes =
  #| s=>new Uint8Array(Buffer.from(s,"base64"))

///|
extern "js" fn os_name() -> String =
  #| ()=>process.platform==='win32'?'Windows':process.getBuiltinModule('os').type()

///|
extern "js" fn node_version() -> String =
  #| ()=>process.version

///|
fn encode(text : String) -> Bytes {
  @utf8.encode(text[:])
}

///|
fn text(bytes : Bytes) -> String raise {
  @utf8.decode(bytes[:], ignore_bom=false)
}

///|
fn read_json(path : String) -> Json raise {
  @json.parse(text(load_bytes(path)))
}

///|
fn write_json(path : String, value : Json) -> Unit {
  write_bytes(path, encode(value.stringify(indent=2) + "\n"))
}

///|
fn obj(value : Json) -> Map[String, Json] raise {
  guard value is Object(m) else {
    fail("Expected object, found " + value.stringify())
  }
  m
}

///|
fn items(value : Json) -> Array[Json] raise {
  guard value is Array(a) else { fail("Expected array") }
  a
}

///|
fn str(value : Json) -> String raise {
  guard value is String(s) else { fail("Expected string") }
  s
}

///|
fn att(value : Json, key : String) -> Json raise {
  guard obj(value).get(key) is Some(x) else { fail("Missing " + key) }
  x
}

///|
fn key(value : Json, name : String) -> String raise {
  str(att(value, name))
}

///|
fn expect(ok : Bool, message : String) -> Unit raise {
  if !ok {
    fail(message)
  }
}

///|
struct Release {
  root : String
  entry : String
  digest : String
  version : String
}

///|
fn extract(data : Bytes, root : String) -> Release raise {
  let filename = "socket-preflight-v" + @preflight.version + ".cjs"
  let seen : Map[String, Bool] = Map([])
  let archive = @zip.read_all(data[:])
  for entry in archive.entries() {
    let name = entry.name()
    expect(
      @deployment.safe_path(name) && !seen.contains(name.to_lower()),
      "Unexpected or duplicate entry: " + name,
    )
    seen[name.to_lower()] = true
    write_bytes(root + "/" + name, entry.data().to_owned())
  }
  let cli = root + "/" + filename
  expect(exists(cli), "Missing " + filename)
  let result = invoke("node", [cli, "--version"], root)
  let version = "SocketPreflight v" + @preflight.version
  expect(
    result[0] == "0" && result[1].trim() == version[:],
    "CLI version mismatch",
  )
  { root, entry: cli, digest: hash(data), version, }
}
