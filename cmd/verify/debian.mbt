///|
/// Keep the two historical fixtures unchanged. Derive only plan.json from
/// debian-fixed.zip. The vendor bytes and licensing metadata are identical.
fn debian_variants() -> Map[String, Bytes] raise {
  let fixed = load_bytes("verification/debian/debian-fixed.zip")
  let z = @zip.read_all(fixed[:])
  let original = @json.parse(text(content(z, "plan.json")))
  let transition = att(original, "transition")
  obj(transition)["name"] = "transition"
  let candidate = att(original, "candidate")
  let plan : Json = {
    "schema_version": 2,
    "environment": att(original, "environment"),
    "baseline": att(original, "baseline"),
    "checkpoints": [transition],
    "candidate": candidate,
  }
  let variants = Map([])
  variants["debian-pending.zip"] = deployment_zip(fixed, plan)
  obj(candidate)["rebind_units"] = ["ssh.socket"]
  variants["debian-rebuilt.zip"] = deployment_zip(fixed, plan)
  obj(plan)["checkpoints"] = []
  variants["debian-pause.zip"] = deployment_zip(fixed, plan)
  obj(candidate).remove("rebind_units")
  variants["debian-alternate.zip"] = deployment_zip(fixed, plan)
  variants
}

///|
fn verify_debian(r : Release) -> Json raise {
  let source = sample(r, "bad")
  let root = r.root + "/debian-"
  let unit = "ssh.socket"
  let both = "cockpit.socket,ssh.socket"
  let pause = sample(r, "pause")
  let rebuilt = sample(r, "rebuilt")
  let other = sample(r, "alternate")
  let summary = root + "receipt.json"
  ignore(r.command(["gate", "--bundle", source, "--report", summary], 1))
  let location = r.command(["summary", summary], 0)
  for word in ["TCP 9090", "cockpit.socket:7", "20-move-port.conf:3"] {
    expect(location.contains(word), "Missing origin " + word)
  }
  let observations : Map[String, Json] = Map([])
  let mut accepted = ""
  for
    (name, proposal, code) in [
      ("missing-recreation", sample(r, "pending"), 2),
      ("strict", rebuilt, 0),
      ("strict-rejects-pause", pause, 2),
      ("review", pause, 2),
      ("confirmed", pause, 0),
      ("swap", other, 3),
    ] {
    let dir = root + name
    let args = [
      "repair-gate", "--original", source, "--proposed", proposal, "--unit", unit,
      "--out", dir,
    ]
    if ["review", "confirmed", "swap"].contains(name) {
      args.append(["--strategy", "--allow-interruption", both])
      if name != "review" {
        args.append(["--accept", accepted])
      }
    }
    if name == "swap" {
      ignore(
        r.command(
          ["gate", "--bundle", other, "--report", root + "standalone.json"],
          0,
        ),
      )
    }
    ignore(r.command(args, code))
    let comparison = read_json(dir + "/comparison.json")
    let analysis = att(comparison, "analysis")
    if name == "review" {
      accepted = key(comparison, "review_id")
      expect(
        accepted.length() == 64 &&
        att(analysis, "affected") == ["cockpit.socket", "ssh.socket"],
        "Affected units",
      )
    }
    if name == "missing-recreation" {
      let timeline = items(att(analysis, "timeline"))
      let pending = items(att(timeline[timeline.length() - 1], "pending"))
      expect(att(pending[0], "since") == "candidate", "First unverified stage")
    }
    let pass = code == 0
    expect(
      exists(dir + "/receipt.json") == pass &&
      exists(dir + "/would-deploy.json") == pass,
      name,
    )
    let digest = hash(load_bytes(proposal))
    expect(key(comparison, "proposed_sha256") == digest, "Candidate identity")
    if pass {
      let receipt = read_json(dir + "/receipt.json")
      let marker = read_json(dir + "/would-deploy.json")
      expect(
        key(receipt, "bundle_sha256") == digest &&
        key(marker, "bundle_sha256") == digest &&
        key(marker, "cli_sha256") == hash(load_bytes(r.entry)),
        name,
      )
      if name == "confirmed" {
        expect(
          key(read_json(dir + "/selection.json"), "review_id") == accepted,
          "Confirmation mismatch",
        )
      }
    }
    observations[name] = {
      "exit_code": code,
      "status": att(analysis, "status"),
      "would_deploy": pass,
      "bundle_sha256": digest,
    }
  }
  println(
    "Debian: conflict 1, pending 2, strict 0, policy 2, review 2, selected 0, swapped 3",
  )
  {
    "zip_sha256": r.digest,
    "observations": Json::object(observations),
    "fixture_only": true,
  }
}
