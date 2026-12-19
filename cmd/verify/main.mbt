///|
fn run(args : ArrayView[String]) -> Unit raise {
  guard args.length() == 3 && ["cli", "paths", "rollout"].contains(args[0]) else {
    fail("Expected SUITE ARCHIVE REPORT")
  }
  let root = temp_root()
  defer clean_temp(root)
  let release = extract(load_bytes(args[1]), root)
  write_json(args[2], replay(release, args[0]))
}

///|
fn main {
  run(@env.args()[2:]) catch { e => abort(e.to_string()) }
}
