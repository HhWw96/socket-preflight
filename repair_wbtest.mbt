///|
fn repair_plan(port : Int32) -> DeploymentPlan {
  let final_stage = timeline_stage(9090)
  let other = test_unit("cockpit.socket", [
    "[Socket]\nListenStream=127.0.0.1:9090",
  ])
  let shared = { ..final_stage, units: [other] + timeline_stage(port).units, }
  {
    baseline: { ..final_stage, units: [other], },
    checkpoints: [{ name: "transition", stage: shared, }],
    candidate: final_stage,
    require_clear: false,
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
  for
    plan in [
      { ..fix, checkpoints: [], },
      {
        ..fix,
        checkpoints: [{ name: "transition", stage: timeline_stage(19091), }],
      },
      { ..fix, candidate: timeline_stage(19091), },
      {
        ..fix,
        candidate: {
          ..fix.candidate,
          environment: { ipv6: "disabled", bindv6only: "0", },
        },
      },
      { ..fix, rebind_units: Map([]), },
      { ..fix, require_clear: true, },
    ] {
    assert_eq(
      compare_repairs(repair_plan(9090), plan, "ssh.socket").exit_code,
      2,
    )
  }
}

///|
test "strategy requires exact affected services and never auto-authorizes downtime" {
  let bad = repair_plan(9090)
  let stop = { ..bad, checkpoints: [], }
  let allowed = ["ssh.socket", "cockpit.socket"]
  let check = fn(plan, names) {
    compare_strategy(bad, plan, "ssh.socket", names)
  }
  let ready = check(stop, allowed)
  assert_eq(ready.status, "review_required")
  assert_eq(ready.exit_code, 2)
  assert_eq(ready.affected, ["cockpit.socket", "ssh.socket"])
  assert_eq(check(stop, ["ssh.socket"]).status, "unverified")
  assert_eq(check(stop, ["ssh.socket", "ssh.socket"]).exit_code, 3)
  assert_eq(
    check({ ..stop, candidate: timeline_stage(19091), }, allowed).status,
    "unverified",
  )
  assert_eq(
    check({ ..stop, require_clear: true, }, allowed).status,
    "unverified",
  )
  assert_eq(check(bad, allowed).status, "conflict")
}

///|
test "strategy eligibility follows the selected blocking pair and gate policy" {
  let base = timeline_stage(9090)
  let peer = test_unit("peer.socket", ["[Socket]\nListenStream=127.0.0.1:9090"])
  let old = test_unit("old.socket", ["[Socket]\nListenStream=127.0.0.1:8090"])
  let next = test_unit("next.socket", ["[Socket]\nListenStream=127.0.0.1:8090"])
  let first = { ..base, units: base.units + [peer, old], }
  let original : DeploymentPlan = {
    baseline: first,
    checkpoints: [
      { name: "overlap", stage: { ..base, units: first.units + [next], }, },
    ],
    candidate: { ..base, units: [next], },
    require_clear: false,
    rebind_units: Map([]),
  }
  let allowed = ["old.socket", "next.socket", "ssh.socket", "peer.socket"]
  let stop = { ..original, checkpoints: [], }
  assert_eq(
    compare_strategy(original, stop, "ssh.socket", allowed).status,
    "unverified",
  )
  assert_eq(
    compare_strategy(original, stop, "next.socket", allowed).status,
    "review_required",
  )
  let strict = { ..original, require_clear: true, }
  assert_eq(
    compare_strategy(
      strict,
      { ..stop, require_clear: true, },
      "ssh.socket",
      allowed,
    ).status,
    "review_required",
  )
}

///|
test "strict comparison ignores comments but preserves duplicate multiplicity" {
  let fix = repair_plan(19091)
  let stage = fix.checkpoints[0].stage
  let with_text = fn(text) {
    let ssh = test_unit("ssh.socket", [text])
    let changed = { ..stage, units: [stage.units[0], ssh], }
    { ..fix, checkpoints: [{ name: "transition", stage: changed, }], }
  }
  let moved = "# comment\n[Socket]\nListenStream=127.0.0.1:19091"
  let bad = repair_plan(9090)
  assert_eq(
    compare_repairs(bad, with_text(moved), "ssh.socket").status,
    "verified",
  )
  let duplicate = with_text(moved + "\nListenStream=127.0.0.1:19092")
  assert_eq(compare_repairs(bad, duplicate, "ssh.socket").status, "unverified")
  let unknown = with_text(moved + "\nListenStream=/tmp/app.sock")
  assert_false(compare_repairs(bad, unknown, "ssh.socket").complete)
}
