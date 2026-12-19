///|
fn run(args : ArrayView[String]) -> Unit raise {
  guard args.length() >= 3 else { fail("Expected SUITE ARCHIVE REPORT") }
  let suite = args[0]
  let data = load_bytes(args[1])
  let output = args[2]
  if suite == "repair" {
    expect(args.length() == 5, "Use repair ARCHIVE REPORT EXPECTED_SHA256 OBSERVATIONS")
    checked_release(data, args[3])
  }
  let root = temp_root()
  defer clean_temp(root)
  let release = extract(data, root)
  match suite {
    "cli" | "paths" | "rollout" => write_json(output, replay(release, suite))
    "repair" => write_json(output, check_repairs(release, Some(args[4])))
    "bundle" => write_json(output,check_bundles(release))
    "pipeline" => write_json(output,delivery(release))
    "public" => {
      write_json(output + "/public-pipeline.json",delivery(release))
      let proof = check_repairs(release, None)
      write_json(output + "/public-repair.json", proof)
      expect(proof == read_json(output + "/repair-checks.json"), "Public repair results differ")
    }
    "release" => {
      let cli = replay(release, "cli")
      let second = temp_root()
      defer clean_temp(second)
      let plans = replay(extract(data, second), "rollout")
      write_json(output, {"cli":cli, "rollout":plans})
    }
    _ => fail("Unknown suite " + suite)
  }
}

///|
fn main {
  run(@env.args()[2:]) catch { e => abort(e.to_string()) }
}
