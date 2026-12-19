///|
fn fixture(root : String) -> @zip.Archive {
  let zip = @zip.Archive()
  let stage : Json = { "root": root, "units": [] }
  let doc : Json = {
    "schema_version": 1,
    "environment": { "ipv6": "enabled", "bindv6only": "0" },
    "baseline": stage,
    "candidate": stage,
  }
  let text = doc.stringify()
  store_entry(zip, "plan.json", @utf8.encode(text[:])[:])
  store_entry(zip, "tree/", b"")
  zip
}

///|
test "ZIP stage resolution uses literal Unix spelling without extracting files" {
  let valid = fixture("tree")
  guard unpack(@zip.write(valid)) is Legacy(_) else {
    fail("Expected legacy plan")
  }
  for name in ["Tree", "../tree", "/tree", "tree/", ""] {
    let bad = @zip.write(fixture(name))
    let denied = try {
      ignore(unpack(bad))
      false
    } catch {
      _ => true
    }
    assert_true(denied)
  }
}

///|
test "implied directories and portable names are checked before plan evaluation" {
  for
    name in [
      "TREE/app", "tree", "tree/NUL.txt", "tree/./file", "tree/CON /x", "tree/x.",
      "tree/xx\\a",
    ] {
    let zip = fixture("tree")
    store_entry(zip, name, b"extra")
    let bytes = @zip.write(zip)
    let denied = try {
      ignore(unpack(bytes))
      false
    } catch {
      _ => true
    }
    assert_true(denied)
  }
}

///|
test "ZIP entry limit includes explicit directories" {
  let zip = fixture("tree")
  for i in 0..<4094 {
    store_entry(zip, "tree/\{i}", b"")
  }
  ignore(unpack(@zip.write(zip)))
  store_entry(zip, "tree/more", b"")
  let bytes = @zip.write(zip)
  let denied = try {
    ignore(unpack(bytes))
    false
  } catch {
    _ => true
  }
  assert_true(denied)
}

///|
test "byte limits include the last byte of the plan and reject one more" {
  let z = fixture("tree")
  guard z.get("plan.json") is Some(data) else { fail("fixture") }
  let limit = 262144
  let padded = Bytes::makei(limit + 1, i => {
    if i < data.length() {
      data[i]
    } else {
      b' '
    }
  })
  assert_true(z.replace("plan.json", padded[:limit]))
  ignore(unpack(@zip.write(z)))
  assert_true(z.replace("plan.json", padded[:]))
  let oversized = @zip.write(z)
  let rejected = try {
    ignore(unpack(oversized))
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}

///|
test "plan duplicate keys are refused even for an otherwise identical value" {
  let z = fixture("tree")
  guard z.get("plan.json") is Some(data) else { fail("fixture") }
  let original = @utf8.decode(data)
  let repeated = "{\"schema_version\":1," + original[1:].to_owned()
  assert_true(z.replace("plan.json", @utf8.encode(repeated[:])[:]))
  let bytes = @zip.write(z)
  let rejected = try {
    ignore(unpack(bytes))
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}
