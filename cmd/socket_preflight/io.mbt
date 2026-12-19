///|
/// Host I/O only. Each open uses the exact spelling of every component.
extern "js" fn fs_info(file : String, operation : String) -> FixedArray[String] =
  #| (file, op) => {
  #|   const fs=process.getBuiltinModule("fs"), path=process.getBuiltinModule("path");
  #|   try {
  #|     const abs=path.resolve(file);
  #|     if(op==="resolve") return [abs];
  #|     if(op==="parent") return [path.dirname(abs)];
  #|     if(op==="create") { fs.mkdirSync(abs); return ["ok"]; }
  #|     const names=dir=>{
  #|       const handle=fs.opendirSync(dir), list=[];
  #|       try {
  #|         for(let entry;(entry=handle.readSync());){
  #|           if(list.length>=4096) throw Error("Snapshot directory exceeds entry limit");
  #|           list.push(entry.name);
  #|         }
  #|       } finally {handle.closeSync();}
  #|       return list;
  #|     };
  #|     if(op==="list") return ["ok",...names(abs).sort()];
  #|     if(op==="exact"){
  #|       let base=path.parse(abs).root;
  #|       for(const part of abs.slice(base.length).split(path.sep).filter(Boolean)) {
  #|         if(!names(base).includes(part)) throw Error("Expected exact spelling of "+part);
  #|         base=path.join(base,part);
  #|         if(fs.lstatSync(base).isSymbolicLink()) throw Error("Linked input");
  #|       }
  #|     }
  #|     const st=fs.lstatSync(abs);
  #|     return [st.isDirectory()?"dir":st.isFile()?"file":"unsupported"];
  #|   } catch(e){return ["error",e.message];}
  #| }

///|
extern "js" fn fs_read(file : String, limit : Int32) -> Bytes =
  #| (file,limit)=>{
  #|   const fs=process.getBuiltinModule("fs");
  #|   try {
  #|     const fd=fs.openSync(file,fs.constants.O_RDONLY|(fs.constants.O_NOFOLLOW||0)|(fs.constants.O_NONBLOCK||0));
  #|     try {
  #|       const a=fs.fstatSync(fd);
  #|       if(!a.isFile()||a.size>limit) return new Uint8Array([1]);
  #|       const bytes=new Uint8Array(a.size+1);
  #|       for(let i=1;i<bytes.length;){
  #|         const n=fs.readSync(fd,bytes,i,bytes.length-i,i-1);
  #|         if(!n) throw Error("changed");
  #|         i+=n;
  #|       }
  #|       const b=fs.fstatSync(fd);
  #|       if(a.size!==b.size||a.mtimeMs!==b.mtimeMs) throw Error("changed");
  #|       return bytes;
  #|     } finally {fs.closeSync(fd);}
  #|   } catch {return new Uint8Array([2]);}
  #| }

///|
extern "js" fn fs_write(path : String, bytes : Bytes) -> String =
  #| (file,data)=>{
  #|   const fs=process.getBuiltinModule("fs"),path=process.getBuiltinModule("path");
  #|   let dir;
  #|   try{
  #|     dir=fs.mkdtempSync(path.join(path.dirname(file),".spf-"));
  #|     const tmp=path.join(dir,"data");
  #|     fs.writeFileSync(tmp,data,{flag:"wx"});
  #|     fs.linkSync(tmp,file);
  #|     return "";
  #|   }catch(e){return e.message;}
  #|   finally{if(dir){try{fs.unlinkSync(path.join(dir,"data"));}catch{} fs.rmdirSync(dir);}}
  #| }

///|
extern "js" fn inside(path : String, root : String) -> Bool =
  #| (file,dir)=>{
  #|   const p=process.getBuiltinModule("path"),fs=process.getBuiltinModule("fs");
  #|   try {
  #|     const dest=p.join(fs.realpathSync(p.dirname(p.resolve(file))),p.basename(file));
  #|     const r=p.relative(fs.realpathSync(dir),dest);
  #|     return r!==".."&&!r.startsWith(".."+p.sep)&&!p.isAbsolute(r);
  #|   }catch{return true;}
  #| }

///|
extern "js" fn sha(data : Bytes) -> String =
  #| b=>process.getBuiltinModule("crypto").createHash("sha256").update(b).digest("hex")

///|
extern "js" fn stderr(text : String) -> Unit =
  #| s=>console.error(s)

///|
fn info(file : String, op : String) -> String raise {
  let reply = fs_info(file, op)
  if reply[0] == "error" {
    fail(reply[1])
  }
  reply[0]
}

///|
fn bounded(file : String, limit~ : Int32 = 33554432) -> Bytes raise {
  if info(file, "exact") != "file" {
    fail("Expected regular file")
  }
  let bytes = fs_read(file, limit)
  if bytes[0] == 1 {
    fail("File exceeds the expanded-size limit")
  }
  if bytes[0] != 0 {
    fail("Cannot read stable input")
  }
  bytes[1:].to_owned()
}

///|
fn save_bytes(file : String, data : Bytes) -> Unit raise {
  let message = fs_write(file, data)
  if message != "" {
    fail(message)
  }
}

///|
fn save(file : String, detail : Json) -> Unit raise {
  let body = detail.stringify(indent=2) + "\n"
  save_bytes(file, @utf8.encode(body[:]))
}

///|
fn document(bytes : Bytes) -> Json raise {
  let text = @utf8.decode(bytes[:], ignore_bom=false)
  @json.parse(text[:], reject_duplicate_keys=true)
}

///|
fn attr(value : Json, name : String) -> Json {
  if value is Object(fields) {
    fields.get(name).unwrap_or(@json.null)
  } else {
    @json.null
  }
}

///|
fn items(value : Json) -> Array[Json] {
  if value is Array(values) {
    values
  } else {
    []
  }
}

///|
fn field(value : Json, name : String) -> String {
  match attr(value, name) {
    String(text) => text
    Null => ""
    other => other.stringify()
  }
}

///|
priv struct Pack {
  archive : @zip.Archive
  mut count : Int32
  mut remaining : Int32
}

///|
fn Pack::insert(self : Pack, key : String, data : Bytes) -> Unit raise {
  self.count += 1
  if self.count > 4096 || data.length() > self.remaining {
    fail("Entry or expanded-size limit")
  }
  self.remaining -= data.length()
  @deployment.store_entry(self.archive, key, data[:])
}

///|
fn Pack::walk(self : Pack, directory : String, prefix : String) -> Unit raise {
  let entries = fs_info(directory, "list")
  if entries[0] != "ok" {
    fail(entries[1])
  }
  for entry in entries[1:] {
    let path = directory + "/" + entry
    let key = prefix + entry
    if !@deployment.safe_path(key) {
      fail("Invalid portable name: \{key}")
    }
    match info(path, "kind") {
      "file" => self.insert(key, bounded(path, limit=self.remaining))
      "dir" => {
        self.insert(key + "/", b"")
        self.walk(path, key + "/")
      }
      _ => fail("Non-regular input: \{path}")
    }
  }
}

///|
fn package_zip(opts : Map[String, String]) -> Unit raise {
  let output = opts["--output"]
  let pack : Pack = { archive: @zip.Archive(), count: 0, remaining: 67108864, }
  if opts.get("--plan") is Some(plan) {
    let data = bounded(plan, limit=262144)
    let base = info(plan, "parent")
    let doc = document(data)
    let stages = [attr(doc, "baseline"), attr(doc, "candidate")] +
      items(attr(doc, "checkpoints"))
    if attr(doc, "transition") != @json.null {
      stages.push(attr(doc, "transition"))
    }
    let directories : Array[String] = []
    for stage in stages {
      guard attr(stage, "root") is String(path) && @deployment.safe_path(path) else {
        fail("Invalid relative stage root")
      }
      if info(base + "/" + path, "exact") != "dir" {
        fail("Expected stage directory")
      }
      directories.push(path)
    }
    let names = fs_info(base, "list")
    if names[0] != "ok" {
      fail(names[1])
    }
    for name in names[1:] {
      if name == "notices" {
        directories.push(name)
      }
      if name == "provenance.json" {
        pack.insert(name, bounded(base + "/" + name))
      }
    }
    directories.sort()
    let selected = []
    for root in directories {
      if selected.any(p => p == root || root.has_prefix(p + "/")) {
        continue
      }
      let path = base + "/" + root
      if info(path, "exact") != "dir" || inside(output, path) {
        fail("Invalid source or output path")
      }
      pack.insert(root + "/", b"")
      pack.walk(path, root + "/")
      selected.push(root)
    }
    pack.insert("plan.json", data)
  } else {
    let base = opts["--input"]
    if info(base, "exact") != "dir" || inside(output, base) {
      fail("Invalid source or output path")
    }
    pack.walk(base, "")
  }
  let data = @zip.write(pack.archive, max_output_bytes=33554432)
  ignore(@deployment.unpack(data))
  save_bytes(output, data)
  println(sha(data))
}
