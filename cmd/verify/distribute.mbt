///|
extern "js" fn moon_path() -> String =
  #| ()=>process.env.MOON_HOME?process.getBuiltinModule("path").join(
  #|  process.env.MOON_HOME,"bin",process.platform==="win32"?"moon.exe":"moon"):"moon"

///|
extern "js" fn list_files(path : String) -> FixedArray[String] =
  #| p=>process.getBuiltinModule("fs").readdirSync(p,{withFileTypes:true})
  #|  .map(e=>(e.isFile()?"f":e.isDirectory()?"d":"?")+e.name).sort()

///|
extern "js" fn rename_file(src : String, dest : String) -> Unit =
  #| (a,b)=>process.getBuiltinModule("fs").renameSync(a,b)

///|
fn moon_cmd(args : Array[String], cwd~ : String = ".") -> String raise {
  let proc = invoke(
    moon_path(),
    FixedArray::makei(args.length(), i => args[i]),
    cwd,
  )
  if proc[0] != "0" {
    fail("moon " + args.join(" ") + "\n" + proc[1] + proc[2])
  }
  proc[1].trim().to_owned()
}

///|
fn sources(path : String, recursive : Bool) -> Array[String] raise {
  let files = []
  for item in list_files(path) {
    let name = item[1:].to_owned()
    if name == "_build" ||
      name == ".mooncakes" ||
      name == ".git" ||
      name == "target" {
      continue
    }
    let full = if path == "." { name } else { path + "/" + name }
    if item.has_prefix("f") {
      files.push(full)
    } else if recursive {
      expect(item.has_prefix("d"), "Non-regular example " + full)
      files.append(sources(full, true))
    }
  }
  files.sort()
  files
}

///|
fn check_consumer() -> Unit raise {
  let dir = temp_root()
  defer clean_temp(dir)
  let library = dir + "/preflight/"
  let consumer = dir + "/consumer"
  for pkg in [".", "bundle", "internal/deployment"] {
    for file in sources(pkg, false) {
      if file == "moon.mod" ||
        file == "README.md" ||
        file.has_suffix("moon.pkg") ||
        (file.has_suffix(".mbt") && !file.has_suffix("test.mbt")) {
        copy_file(file, library + file)
      }
    }
  }
  for file in ["main.mbt", "moon.mod", "moon.pkg"] {
    copy_file("examples/moonbit_consumer/" + file, consumer + "/" + file)
  }
  write_bytes(dir + "/moon.work", b"members = [\"preflight\", \"consumer\"]\n")
  for name, bytes in debian_variants() {
    write_bytes(consumer + "/samples/" + name, bytes)
  }
  copy_file(
    "verification/debian/debian-bad.zip",
    consumer + "/samples/debian-bad.zip",
  )
  let output = moon_cmd(
    ["run", "--target", "js", "--frozen", "--deny-warn", ".", "--", "samples"],
    cwd=consumer,
  )
  let expected = [
    "transition: legacy.socket and next.socket overlap on TCP 45391", "preview: legacy.socket both -> ipv6-only",
    "timeline: switch needs recreation before candidate", "repair: one conflict resolved with final port preserved",
    "strategy: explicit review required", "candidate: selective recreation verified",
    "ZIP: conflict, pending recreation, verified repair, strategy review", "Debian: TCP 9090 cockpit.socket:7 + 20-move-port.conf:3",
    "SSH: candidate recreation required -> verified, pause still requires review",
  ]
  expect(
    output.replace_all(old="\r\n", new="\n") == expected.join("\n"),
    "Consumer differs: " + output,
  )
  println(output)
}

///|
fn write_atomic(path : String, data : Bytes) -> Unit {
  let tmp = path + ".building"
  write_bytes(tmp, data)
  rename_file(tmp, path)
}

///|
/// Keep all names in the release allow-list and archive in sorted order.
/// Distinct target directories let the CLI and this runner build independently.
fn build_release() -> Bytes raise {
  let stem = "socket-preflight-v" + @preflight.version
  let manifest = text(load_bytes("moon.mod"))
  expect(
    manifest.contains("version = \"" + @preflight.version + "\""),
    "Manifest and CLI disagree",
  )
  for task in ["check", "test", "build"] {
    let flags = [
      task, "--target", "js", "--frozen", "--deny-warn", "--target-dir", "_build/distribution",
    ]
    if task == "build" {
      flags.append(["--release", "cmd/socket_preflight"])
    }
    println(moon_cmd(flags))
  }
  let tool = load_bytes(
    "_build/distribution/js/release/build/cmd/socket_preflight/socket_preflight.js",
  )
  let entry = stem + ".cjs"
  let dir = temp_root()
  defer clean_temp(dir)
  let executable = dir + "/" + entry
  write_bytes(executable, tool)
  let help = invoke("node", [executable], dir)
  let version = invoke("node", [executable, "--version"], dir)
  expect(
    help[0] == "0" && help[1].contains("same-namespace group"),
    "Missing usage",
  )
  expect(
    version[0] == "0" &&
    version[1].trim().to_owned() == "SocketPreflight v" + @preflight.version,
    "Version",
  )
  let files = [
    "README.md", "CHANGELOG.md", "LICENSE", "LICENSE-APACHE-2.0", "NOTICE-MOONBIT-CORE",
    "THIRD_PARTY.md", "LICENSE-LGPL-2.1", "LICENSE-CC0-1.0", "DEMO.md", entry, "samples/debian-bad.zip",
    "samples/debian-fixed.zip",
  ]
  files.append(sources("examples", true))
  files.sort()
  let z = @zip.Archive()
  for name in files {
    let bytes = if name == entry {
      tool
    } else if name.has_prefix("samples/") {
      load_bytes("verification/debian/" + name[8:].to_owned())
    } else {
      load_bytes(name)
    }
    @deployment.store_entry(z, name, bytes[:])
  }
  for name, data in debian_variants() {
    @deployment.store_entry(z, "samples/" + name, data[:])
  }
  let archive = @zip.write(z, max_output_bytes=33554432)
  ignore(audit(archive))
  let bundle_file = stem + ".zip"
  write_atomic("dist/" + entry, tool)
  write_atomic("dist/" + bundle_file, archive)
  let entries = []
  for file in sources("dist", false) {
    let leaf = file[5:].to_owned()
    if leaf.has_prefix("socket-preflight-v") &&
      (leaf.has_suffix(".zip") || leaf.has_suffix(".cjs")) {
      entries.push(hash(load_bytes(file)) + "  " + leaf)
    }
  }
  let checksums = entries.join("\n") + "\n"
  write_atomic("dist/SHA256SUMS", encode(checksums))
  println(stem + " " + hash(archive))
  archive
}
