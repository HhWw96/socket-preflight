///|
fn timeline_stage(port : Int32) -> StageInput {
  let u = test_unit("ssh.socket", ["[Socket]\nListenStream=127.0.0.1:\{port}"])
  {
    units: [u],
    environment: { ipv6: "enabled", bindv6only: "0", },
    rebind_all: false,
  }
}

///|
test "first missing rebind persists across a steady checkpoint and survives late confirmation" {
  let next = timeline_stage(9090)
  let plan : DeploymentPlan = {
    baseline: timeline_stage(19091),
    checkpoints: [
      { name: "switch", stage: next, },
      { name: "steady", stage: next, },
    ],
    candidate: next,
    require_clear: false,
    rebind_units: Map([("candidate", ["ssh.socket"])]),
  }
  let trace = trace_rebinds(plan).unwrap()
  assert_eq(trace[0].changes[0].before[0].port, 19091)
  assert_eq(trace[0].changes[0].after[0].port, 9090)
  assert_eq(trace[1].pending[0].since, "switch")
  assert_true(trace[1].changes.is_empty())
  assert_true(trace[2].pending.is_empty())
  assert_eq(plan.evaluate().exit_code, 2)
  let fixed = { ..plan, rebind_units: Map([("switch", ["ssh.socket"])]), }
  assert_true(trace_rebinds(fixed).unwrap().all(s => s.pending.is_empty()))
  assert_eq(fixed.evaluate().exit_code, 0)
  let bad = { ..plan, rebind_units: Map([("switch", ["absent.socket"])]), }
  assert_true(trace_rebinds(bad) is Err(_))
}

///|
test "pending state follows retained units only; confirming a different active unit is insufficient" {
  let old = timeline_stage(19091)
  let next = timeline_stage(9090)
  let other = test_unit("side.socket", ["[Socket]\nListenStream=127.0.0.1:9091"])
  let plan : DeploymentPlan = {
    baseline: old,
    checkpoints: [
      { name: "switch", stage: { ..next, units: next.units + [other], }, },
      { name: "stop", stage: { ..next, units: [], }, },
    ],
    candidate: next,
    require_clear: false,
    rebind_units: Map([("switch", ["side.socket"])]),
  }
  let trace = trace_rebinds(plan).unwrap()
  assert_eq(trace[0].pending[0].unit, "ssh.socket")
  assert_true(trace[1].pending.is_empty() && trace[2].pending.is_empty())
  let all = {
    ..plan,
    checkpoints: [{ name: "switch", stage: { ..next, rebind_all: true, }, }],
    rebind_units: Map([]),
  }
  assert_true(trace_rebinds(all).unwrap()[0].pending.is_empty())
}
