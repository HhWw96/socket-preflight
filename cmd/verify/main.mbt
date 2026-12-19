///|
fn run(args : ArrayView[String]) -> Unit raise {
  if args.length() == 1 && args[0] == "build" {
    ignore(build_release())
    return
  }
  if args.length() == 1 && args[0] == "consumer" {
    check_consumer()
    return
  }
  match args {
    ["source"] => {
      source("_build/source-validation")
      return
    }
    ["source", dir] => {
      source(dir)
      return
    }
    ["accept", path, digest, dir] => {
      expect(!exists(dir), "Choose a new report directory")
      run_acceptance(load_bytes(path), digest, dir)
      return
    }
    ["parity", first, second, out] => {
      write_json(out, compare_paths(read_json(first), read_json(second)))
      return
    }
    _ => ()
  }
  guard args.length() >= 3 else { fail("Expected SUITE ARCHIVE REPORT") }
  let suite = args[0]
  let data = load_bytes(args[1])
  let output = args[2]
  if suite == "public" {
    checked_release(
      data,
      key(read_json(output + "/local/acceptance.json"), "zip_sha256"),
    )
  }
  if suite == "repair" {
    expect(
      args.length() == 5,
      "Use repair ARCHIVE REPORT EXPECTED_SHA256 OBSERVATIONS",
    )
    checked_release(data, args[3])
  }
  if suite == "timings" {
    write_json(output, measure_packages(data))
    return
  }
  let root = temp_root()
  defer clean_temp(root)
  let release = extract(data, root)
  match suite {
    "debian" => write_json(output, verify_debian(release))
    "licenses" => write_json(output, audit(data))
    "cli" | "paths" | "rollout" => write_json(output, replay(release, suite))
    "repair" => write_json(output, check_repairs(release, Some(args[4])))
    "bundle" => write_json(output, check_bundles(release))
    "pipeline" => write_json(output, delivery(release))
    "public" => {
      write_json(output + "/debian-scenarios.json", verify_debian(release))
      write_json(output + "/license-audit.json", audit(data))
      write_json(output + "/public-pipeline.json", delivery(release))
      let proof = check_repairs(release, None)
      write_json(output + "/public-repair.json", proof)
      expect(
        proof == read_json(output + "/repair-checks.json"),
        "Public repair results differ",
      )
    }
    "release" => {
      let cli = replay(release, "cli")
      let second = temp_root()
      defer clean_temp(second)
      let plans = replay(extract(data, second), "rollout")
      write_json(output, { "cli": cli, "rollout": plans })
    }
    _ => fail("Unknown suite " + suite)
  }
}

///|
fn main {
  run(@env.args()[2:]) catch {
    e => abort(e.to_string())
  }
}
