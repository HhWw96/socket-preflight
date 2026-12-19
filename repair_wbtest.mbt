///|
fn repair_plan(port : Int) -> DeploymentPlan {
  let final_stage = timeline_stage(9090)
  let other = test_unit("cockpit.socket", ["[Socket]\nListenStream=127.0.0.1:9090"])
  let shared = { ..final_stage, units: [other] + timeline_stage(port).units }
  {
    baseline: { ..final_stage, units: [other] },
    checkpoints: [{ name: "transition", stage: shared }],
    candidate: final_stage, require_clear: false,
    rebind_units: Map([("candidate", ["ssh.socket"])]),
  }
}

///|
test "strict repair verifies the target and the original conflict" {
  let bad = repair_plan(9090)
  let fix = repair_plan(19091)
  let diff = compare_repairs(bad, fix, "ssh.socket")
  assert_eq(diff.status, "verified")
  assert_eq(diff.stages[0].resolved.length(), 1)
  assert_eq(diff.timeline[1].changes[0].before[0].port, 19091)
  assert_eq(compare_repairs(fix, fix, "ssh.socket").exit_code, 2)
  assert_eq(compare_repairs(bad, bad, "ssh.socket").exit_code, 1)
  assert_eq(compare_repairs(bad, fix, "other.socket").exit_code, 2)
  assert_eq(compare_repairs(bad, fix, "wrong").exit_code, 3)
}

///|
test "a missing participant, moved goal or absent declaration cannot count as a repair" {
  let fix = repair_plan(19091)
  for plan in [
    { ..fix, checkpoints: [] },
    { ..fix, checkpoints: [{name: "transition", stage: timeline_stage(19091)}] },
    { ..fix, candidate: timeline_stage(19091) },
    { ..fix, candidate: { ..fix.candidate, environment: { ipv6: "disabled", bindv6only: "0" } } },
    { ..fix, rebind_units: Map([]) },
    { ..fix, require_clear: true },
  ] {
    assert_eq(compare_repairs(repair_plan(9090), plan, "ssh.socket").exit_code, 2)
  }
}
