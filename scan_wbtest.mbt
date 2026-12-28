///|
fn source_line(result : Listener) -> Int32? {
  result.setting.source.line
}

///|
fn test_unit(name : String, texts : Array[String]) -> UnitInput {
  let fragment = "vendor/" + name
  let paths = texts.mapi((i, _) => {
    if i == 0 {
      fragment
    } else {
      "local/\{name}.d/\{i}.conf"
    }
  })
  {
    name,
    plan: {
      fragment: Some(fragment),
      drop_ins: paths[1:].to_owned(),
      shadowed: [],
    },
    files: texts.mapi((i, text) => { path: paths[i], text, }),
    discovery_issues: [],
  }
}

///|
fn compare_config(
  first : Array[String],
  second : Array[String],
  ipv6~ : String = "enabled",
  bindv6only~ : String = "unknown",
) -> Report {
  analyze([test_unit("a.socket", first), test_unit("b.socket", second)], {
    ipv6,
    bindv6only,
  })
}

///|
test "same-unit overlap reports both effective sources" {
  let unit = test_unit("a.socket", [
    "[Socket]\nListenStream=0.0.0.0:45391", "[Socket]\nListenStream=127.0.0.1:45391",
  ])
  let env = Environment::{ ipv6: "disabled", bindv6only: "unknown", }
  let result = analyze([unit], env)
  inspect(result.exit_code, content="1")
  inspect(result.conflict_count, content="1")
  let conflict = result.conflicts[0]
  assert_eq(conflict.first.unit, conflict.second.unit)
  assert_eq(conflict.first.setting.source.path, "vendor/a.socket")
  assert_eq(conflict.second.setting.source.path, "local/a.socket.d/1.conf")
  let reset = test_unit("a.socket", [
    unit.files[0].text,
    "[Socket]\nListenStream=\nListenStream=127.0.0.1:45391",
  ])
  assert_eq(analyze([reset], env).exit_code, 0)
}

///|
test "intentional target changes have a separate comparison entry point" {
  let v4 = ["[Socket]\nListenStream=127.0.0.1:45391"]
  let v6 = ["[Socket]\nListenStream=[::]:45391"]
  let before = compare_config(v4, v6, bindv6only="1")
  let after = compare_config(v4, v6, bindv6only="0")
  assert_eq(compare_reports(before, after).exit_code, 3)
  let changed = compare_target_reports(before, after)
  assert_eq(changed.exit_code, 1)
  assert_eq(changed.new_conflicts[0].code, "dual_stack_overlap")
}

///|
test "indexed counts and capped ordering match all listener pairs" {
  let inputs = []
  let addresses = [
    "127.0.0.1:45391", "[::ffff:127.0.0.1]:45391", "127.0.0.2:45391", "[::1]:45391",
    "[::]:45391", "0.0.0.0:45391",
  ]
  for index in 0..<48 {
    let address = addresses[index % addresses.length()]
    // Every unit also contributes to a different port with concrete addresses.
    inputs.push(
      test_unit("u\{index}.socket", [
        "[Socket]\nBindIPv6Only=both\nListenStream=\{address}\nListenStream=127.0.0.1:45392",
      ]),
    )
  }
  let report = analyze(inputs, { ipv6: "enabled", bindv6only: "unknown", })
  let seen : Array[Listener] = []
  let expected : Array[Conflict] = []
  for unit in report.units {
    for second in unit.comparable_listeners {
      for first in seen {
        if conflict_kind(first, second) is Some(code) {
          expected.push({ code, port: second.port, first, second, })
        }
      }
      seen.push(second)
    }
  }
  assert_true(expected.length() > max_reported_conflicts)
  assert_eq(report.conflict_count, expected.length())
  assert_eq(
    report.conflicts_omitted,
    expected.length() - max_reported_conflicts,
  )
  assert_eq(
    @json.to_json(report.conflicts).stringify(),
    @json.to_json(expected[:max_reported_conflicts].to_owned()).stringify(),
  )
}

///|
test "basename precedence is applied before alphabetical ordering" {
  let selected = select_files([
    {
      fragment: Some("etc/a.socket"),
      drop_ins: [{ basename: "20-change.conf", path: "etc/20-change.conf", }],
    },
    {
      fragment: Some("usr/a.socket"),
      drop_ins: [
        { basename: "90-reset.conf", path: "usr/90-reset.conf", },
        { basename: "20-change.conf", path: "usr/20-change.conf", },
        { basename: "10-early.conf", path: "usr/10-early.conf", },
      ],
    },
  ])
  assert_eq(selected.fragment, Some("etc/a.socket"))
  assert_eq(selected.drop_ins, [
    "usr/10-early.conf", "etc/20-change.conf", "usr/90-reset.conf",
  ])
  assert_eq(selected.shadowed.map(x => x.winner), [
    "etc/20-change.conf", "etc/a.socket",
  ])
}

///|
test "append keeps active records and points to the actual changed line" {
  let report = compare_config(
    ["[Socket]\nListenStream=[::]:45391\nBindIPv6Only=both"],
    [
      "[Socket]\nListenStream=127.0.0.1:45392\n", "[Socket]\n# new listener\nListenStream=127.0.0.1:45391",
    ],
  )
  assert_eq(report.exit_code, 1)
  assert_eq(report.conflicts[0].code, "dual_stack_overlap")
  assert_eq(source_line(report.conflicts[0].first), Some(2))
  assert_eq(source_line(report.conflicts[0].second), Some(3))
  assert_eq(
    report.conflicts[0].second.setting.source.path,
    "local/b.socket.d/1.conf",
  )
  assert_eq(report.units[1].active_listen.length(), 2)
}

///|
test "an empty known Listen directive clears the complete list" {
  let report = compare_config(["[Socket]\nListenStream=127.0.0.1:45391"], [
    "[Socket]\nListenStream=0.0.0.0:45391\nListenDatagram=12345", "[Socket]\nListenDatagram=\nListenStream=127.0.0.1:45392",
  ])
  assert_eq(report.exit_code, 0)
  assert_eq(report.units[1].resets[0].cleared.map(l => l.key), [
    "ListenStream", "ListenDatagram",
  ])
  assert_eq(report.units[1].active_listen.map(l => l.value), ["127.0.0.1:45392"])
}

///|
test "BOM CRLF and continued lines preserve physical ranges" {
  let config = "\u{feff}[Socket]\r\nListenStream=\\\r\n# continuation comment\r\n  [::]:45391\r\nBindIPv6Only=true\r\n"
  let report = compare_config([config], [
    "[Socket]\nListenStream=127.0.0.1:45391",
  ])
  assert_eq(report.exit_code, 0)
  let listener = report.units[0].comparable_listeners[0]
  assert_eq(
    (listener.setting.source.line, listener.setting.source.end_line),
    (Some(2), Some(4)),
  )
  assert_eq(listener.ipv6_mode, Some("ipv6-only"))
}

///|
test "bare ports use target IPv6 capability and kernel default" {
  let a = ["[Socket]\nListenStream=45391"]
  let b = ["[Socket]\nListenStream=127.0.0.1:45391"]
  assert_eq(compare_config(a, b, ipv6="unknown").exit_code, 2)
  assert_eq(compare_config(a, b).exit_code, 2)
  assert_eq(
    compare_config(a, b, bindv6only="0").conflicts[0].code,
    "dual_stack_overlap",
  )
  assert_eq(compare_config(a, b, bindv6only="1").exit_code, 0)
  assert_eq(
    compare_config(a, b, ipv6="disabled").conflicts[0].first.endpoint,
    "0.0.0.0:45391",
  )
}

///|
test "canonical IPv6 equality is independent of wildcard default" {
  let report = compare_config(
    ["[Socket]\nListenStream=[2001:0Db8:0:0:0:0:0:1]:45391"],
    ["[Socket]\nListenStream=[2001:db8::1]:45391"],
  )
  assert_eq(report.conflicts[0].code, "same_address")
  assert_eq(report.conflicts[0].first.endpoint, "[2001:db8::1]:45391")
}

///|
test "loopback IPv6 is not a dual-stack wildcard" {
  let report = compare_config(
    ["[Socket]\nListenStream=[::1]:45391\nBindIPv6Only=both"],
    ["[Socket]\nListenStream=0.0.0.0:45391"],
  )
  assert_eq(report.exit_code, 0)
}

///|
test "scoped and mapped addresses do not produce a clear result" {
  let b = ["[Socket]\nListenStream=0.0.0.0:45391"]
  for
    rvalue in [
      "[::ffff:127.0.0.1]:45391", "[::FFFF:7f00:1]:45391", "[fe80::1]:45391", "[fe80::1]:45391%eth0",
      "[1::2::3]:45391", "0", "045391",
    ] {
    let report = compare_config(["[Socket]\nListenStream=\{rvalue}"], b)
    assert_eq(report.exit_code, 2)
    assert_eq(report.units[0].comparable_listeners.length(), 0)
  }
}

///|
test "binding flags use the effective last value and its source" {
  let a = [
    "[Socket]\nListenStream=0.0.0.0:45391\nBindToDevice=eth0\nReusePort=1",
  ]
  let b = ["[Socket]\nListenStream=127.0.0.1:45391"]
  let blocked = compare_config(a, b)
  assert_eq(blocked.exit_code, 2)
  assert_eq(blocked.units[0].issues.length(), 2)
  let restored = compare_config(
    [a[0], "[Socket]\nBindToDevice=*\nReusePort=no"],
    b,
  )
  assert_eq(restored.exit_code, 1)
  assert_eq(restored.conflicts[0].code, "wildcard_overlap")
}

///|
test "a different namespace and malformed sources never imply clear" {
  let b = ["[Socket]\nListenStream=127.0.0.1:45391"]
  assert_eq(
    compare_config(
      ["[Socket]\nListenStream=0.0.0.0:45391\nPrivateNetwork=yes"],
      b,
    ).exit_code,
    2,
  )
  assert_eq(
    compare_config(["[Socket\nListenStream=0.0.0.0:45391"], b).exit_code,
    3,
  )
  assert_eq(compare_config(["[Socket]\nListenStream="], b).exit_code, 3)
}

///|
test "an unsupported separator inside a comment cannot hide assignments" {
  let b = ["[Socket]\nListenStream=127.0.0.1:45391"]
  for separator in ["\u{0}", "\r"] {
    let a = ["[Socket]\n# comment\{separator}ListenStream=0.0.0.0:45391\n"]
    let result = compare_config(a, b)
    assert_eq(result.exit_code, 3)
    assert_eq(result.units[0].issues[0].source.unwrap().line, Some(2))
  }
}

///|
test "a removed socket can return with confirmed bindings after an uncertain stage" {
  let v6 = test_unit("v6.socket", ["[Socket]\nListenStream=[::]:45391"])
  let v4 = test_unit("v4.socket", ["[Socket]\nListenStream=127.0.0.1:45391"])
  let initial = Environment::{ ipv6: "enabled", bindv6only: "1", }
  let changed = { ..initial, bindv6only: "0", }
  let mixed = StageInput::{
    units: [v6, v4],
    environment: changed,
    rebind_all: false,
  }
  let report = analyze_staged_rollout(
    { units: [v6], environment: initial, rebind_all: false, },
    [
      { name: "retained", stage: mixed, },
      { name: "removed", stage: { ..mixed, units: [v4], }, },
    ],
    mixed,
  )
  assert_eq(report.exit_code, 1)
  assert_eq(report.complete, false)
  assert_eq(report.issues.length(), 1)
  assert_eq(report.checkpoints.map(checkpoint => checkpoint.name), ["removed"])
  assert_eq(
    report.candidate.map_or(0, result => result.new_conflicts.length()),
    1,
  )
}

///|
test "retained binding comparison ignores order and source positions and preserves multiplicity" {
  let env = Environment::{ ipv6: "enabled", bindv6only: "1", }
  let first = "ListenStream=127.0.0.1:45391"
  let second = "ListenStream=127.0.0.1:45392"
  let snapshot = fn(text : String) -> StageInput {
    {
      units: [test_unit("legacy.socket", [text])],
      environment: env,
      rebind_all: false,
    }
  }
  let baseline = snapshot("[Socket]\n\{first}\n\{second}\n")
  let moved_lines = snapshot("[Socket]\n# modified\n\{second}\n\{first}\n")
  let duplicated = snapshot("[Socket]\n\{first}\n\{second}\n\{first}\n")
  assert_eq(analyze_staged_rollout(baseline, [], moved_lines).exit_code, 0)
  assert_eq(analyze_staged_rollout(baseline, [], duplicated).exit_code, 2)
}

///|
test "the snapshot checkpoint interfaces still compare resolved bindings" {
  let before = test_unit("legacy.socket", [
    "[Socket]\nListenStream=127.0.0.1:45391",
  ])
  let after = test_unit("legacy.socket", [
    "[Socket]\nListenStream=127.0.0.1:45392",
  ])
  let input = CheckpointRolloutInput::{
    baseline: [before],
    checkpoints: [],
    candidate: [after],
    environment: { ipv6: "enabled", bindv6only: "1", },
  }
  assert_eq(analyze_checkpoint_rollout(input).exit_code, 0)
  assert_eq(analyze_strict_checkpoint_rollout(input).exit_code, 0)
}

///|
test "each extra equal binding pair is a regression, even within one unit" {
  let env : Environment = { ipv6: "enabled", bindv6only: "0", }
  let line = "ListenStream=127.0.0.1:45177\n"
  let two = [test_unit("share.socket", ["[Socket]\n" + line + line])]
  let three = [test_unit("share.socket", ["[Socket]\n" + line + line + line])]
  let before = analyze(two, env)
  let after = analyze(three, env)
  let grew = compare_reports(before, after)
  assert_eq(grew.exit_code, 1)
  assert_eq(grew.existing_conflicts.length(), 1)
  assert_eq(grew.new_conflicts.length(), 2)
  assert_true(grew.new_conflicts.all(c => source_line(c.second) == Some(4)))
  let shrink = compare_reports(after, before)
  assert_eq(shrink.exit_code, 0)
  assert_eq(shrink.resolved_conflicts.length(), 2)
  assert_eq(compare_reports(after, after).existing_conflicts.length(), 3)
  let migration = analyze_rollout({
    baseline: two,
    transition: Some(three),
    candidate: two,
    environment: env,
  })
  assert_eq(migration.exit_code, 1)
  assert_eq(migration.transition.unwrap().new_conflicts.length(), 2)
}

///|
test "truncated equal conflict pairs cannot establish a clean comparison" {
  let line = "ListenStream=127.0.0.1:45177\n"
  let lines : Array[String] = []
  for _ in 0..<24 {
    lines.push(line)
  }
  let scan = analyze(
    [test_unit("share.socket", ["[Socket]\n" + lines.join("")])],
    { ipv6: "enabled", bindv6only: "0", },
  )
  let result = compare_reports(scan, scan)
  assert_eq(scan.conflicts_omitted, 20)
  assert_eq(result.existing_conflicts.length(), 256)
  assert_eq(result.exit_code, 2)
  assert_false(result.complete)
}

///|
test "preview explains retained sockets, ignores add/remove and does not authorize rebind" {
  let env = Environment::{ ipv6: "enabled", bindv6only: "0", }
  let unit = fn(name : String, port : Int32) {
    test_unit(name, ["[Socket]\nListenStream=127.0.0.1:\{port}"])
  }
  let old : StageInput = {
    units: [
      unit("gone.socket", 4001),
      unit("z.socket", 4002),
      unit("a.socket", 4003),
    ],
    environment: env,
    rebind_all: false,
  }
  let next = {
    ..old,
    units: [
      unit("new.socket", 4004),
      unit("z.socket", 4005),
      unit("a.socket", 4003),
    ],
  }
  guard preview_rebinds(old, { ..next, rebind_all: true, }) is Ok(changes) else {
    abort("Expected complete preview")
  }
  assert_eq(changes.length(), 1)
  assert_eq(changes[0].unit, "z.socket")
  assert_true(changes[0].bindings_changed)
  assert_false(changes[0].environment_changed)
  assert_eq(changes[0].before[0].port, 4002)
  assert_eq(changes[0].after[0].port, 4005)
  assert_eq(source_line(changes[0].after[0]), Some(2))
  assert_eq(analyze_staged_rollout(old, [], next).exit_code, 2)
  let changed = { ..next, environment: { ..env, bindv6only: "1", }, }
  guard preview_rebinds(old, changed) is Ok(both) else {
    abort("Expected complete target change")
  }
  assert_eq(both.map(c => c.unit), ["a.socket", "z.socket"])
  assert_true(both.all(c => c.environment_changed))
  assert_false(both[0].bindings_changed)
  assert_true(both[1].bindings_changed)
}

///|
test "preview refuses incomplete snapshots and follows signature equivalence" {
  let stage = fn(text : String) -> StageInput {
    {
      units: [test_unit("a.socket", [text])],
      environment: { ipv6: "enabled", bindv6only: "0", },
      rebind_all: false,
    }
  }
  let a = "ListenStream=127.0.0.1:4500\n"
  let b = "ListenStream=127.0.0.1:4501\n"
  let old = stage("[Socket]\n" + a + b)
  assert_true(preview_rebinds(old, stage("[Socket]\n" + b + a)) is Ok([]))
  assert_true(preview_rebinds(old, stage("[Socket]\n" + a + b + a)) is Ok([_]))
  assert_true(
    preview_rebinds(old, stage("[Socket]\nListenDatagram=4500")) is Err(_),
  )
  assert_true(preview_rebinds(stage(""), old) is Err(_))
  assert_true(
    preview_rebinds(old, { ..old, units: old.units + old.units, }) is Err(_),
  )
  assert_true(preview_rebinds(old, { ..old, units: [], }) is Ok([]))
}

///|
test "wildcard index matches exhaustive pair counts and order for all address mode pairs" {
  let patterns = [
    ("127.0.0.1", "both"),
    ("127.0.0.2", "both"),
    ("0.0.0.0", "both"),
    ("[::ffff:127.0.0.1]", "both"),
    ("[::1]", "both"),
    ("[::]", "both"),
    ("[::]", "ipv6-only"),
    ("[::]", "default"),
  ]
  for (host, mode) in patterns {
    for (other, other_mode) in patterns {
      let a = ["[Socket]\nBindIPv6Only=\{mode}\nListenStream=\{host}:45177"]
      let b = [
        "[Socket]\nBindIPv6Only=\{other_mode}\nListenStream=\{other}:45177",
      ]
      let result = compare_config(a, b)
      let x = result.units[0].comparable_listeners[0]
      let y = result.units[1].comparable_listeners[0]
      match conflict_kind(x, y) {
        Some(code) => {
          assert_eq(result.conflict_count, 1)
          assert_eq(result.conflicts[0].code, code)
        }
        None => assert_eq(result.conflict_count, 0)
      }
    }
  }
}

///|
test "dense wildcard groups retain exact totals after the report cap" {
  let units = []
  for i in 0..<64 {
    let lines = ["[Socket]", "BindIPv6Only=both"]
    for _ in 0..<8 {
      lines.push("ListenStream=[::]:45177")
    }
    units.push(test_unit("dense-\{i}.socket", [lines.join("\n")]))
  }
  let result = analyze(units, { ipv6: "enabled", bindv6only: "0", })
  assert_eq(result.conflict_count, 130816)
  assert_eq(result.conflicts.length(), 256)
  assert_eq(result.conflicts_omitted, 130560)
}
