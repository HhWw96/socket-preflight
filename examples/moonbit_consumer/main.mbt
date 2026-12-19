///|
fn selected_socket(name : String, text : String) -> @preflight.UnitInput {
  let path = "usr/lib/systemd/system/" + name
  let plan = @preflight.select_files([{ fragment: Some(path), drop_ins: [] }])
  { name, plan, files: [{ path, text }], discovery_issues: [] }
}

///|
fn main {
  let legacy = selected_socket(
    "legacy.socket", "[Socket]\nBindIPv6Only=both\nListenStream=[::]:45391\n",
  )
  let next = selected_socket(
    "next.socket", "[Socket]\nListenStream=127.0.0.1:45391\n",
  )
  let result = @preflight.analyze_rollout({
    baseline: [legacy],
    transition: Some([legacy, next]),
    candidate: [next],
    environment: { ipv6: "enabled", bindv6only: "unknown" },
  })
  guard result.transition is Some(overlap) &&
    result.exit_code == 1 &&
    overlap.new_conflicts.length() == 1 else {
    abort("Expected exactly one new conflict in the transition")
  }
  let conflict = overlap.new_conflicts[0]
  println("transition: \{conflict.first.unit} and \{conflict.second.unit} overlap on TCP \{conflict.port}")
  let baseline : @preflight.StageInput = {
    units: [legacy], environment: { ipv6: "enabled", bindv6only: "1" },
    rebind_all: false,
  }
  let narrowed = selected_socket(
    "legacy.socket", "[Socket]\nBindIPv6Only=ipv6-only\nListenStream=[::]:45391\n",
  )
  let candidate = { ..baseline, units: [narrowed, next], }
  guard @preflight.preview_rebinds(baseline, candidate) is Ok([change]) &&
    change.unit == "legacy.socket" && change.bindings_changed &&
    change.before[0].ipv6_mode == Some("both") &&
    change.after[0].ipv6_mode == Some("ipv6-only") else {
    abort("Expected one retained unit with a changed IPv6 mode")
  }
  println("preview: \{change.unit} both -> ipv6-only")
  // A preview is not evidence that the listener was actually recreated.
  let pending = @preflight.analyze_staged_rollout(baseline, [], candidate, require_clear=true)
  let passed = @preflight.analyze_staged_rollout_with_rebinds(
    baseline, [], candidate, Map([("candidate", ["legacy.socket"])]), require_clear=true,
  )
  guard pending.exit_code == 2 && passed.exit_code == 0 && passed.complete else {
    abort("Expected verified recreation of legacy.socket to allow the candidate")
  }
  let chain : @preflight.DeploymentPlan = {
    baseline, checkpoints: [{ name: "switch", stage: candidate }], candidate,
    require_clear: true, rebind_units: Map([("candidate", ["legacy.socket"])]),
  }
  guard @preflight.trace_rebinds(chain) is Ok([first, last]) &&
    first.pending[0].since == "switch" && last.pending.is_empty() else {
    abort("Late confirmation must not erase the switch gap")
  }
  println("timeline: switch needs recreation before candidate")
  let temp = selected_socket("next.socket", "[Socket]\nListenStream=127.0.0.1:45392\n")
  let original : @preflight.DeploymentPlan = {
    baseline,
    checkpoints: [{ name: "transition", stage: { ..baseline, units: [legacy, next] } }],
    candidate: { ..baseline, units: [next] }, require_clear: false, rebind_units: Map([]),
  }
  let proposed = { ..original,
    checkpoints: [{ name: "transition", stage: { ..baseline, units: [legacy, temp] } }],
    rebind_units: Map([("candidate", ["next.socket"])]),
  }
  let proof = @preflight.compare_repairs(original, proposed, "next.socket")
  guard proof.status == "verified" && proof.stages[0].resolved.length() == 1 else {
    abort("Expected the original overlap to be resolved")
  }
  println("repair: one conflict resolved with final port preserved")
  let alternate = @preflight.compare_strategy(
    original, { ..original, checkpoints: [] }, "next.socket", ["legacy.socket", "next.socket"],
  )
  guard alternate.status == "review_required" && alternate.exit_code == 2 else {
    abort("A strategy change must await confirmation")
  }
  println("strategy: explicit review required")
  println("candidate: selective recreation verified")
}
