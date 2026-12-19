///|
fn fixture(root : String) -> @zip.Archive {
  let zip = @zip.Archive()
  let stage : Json = { "root":root, "units":[] }
  let doc : Json = {
    "schema_version":1, "environment":{"ipv6":"enabled","bindv6only":"0"},
    "baseline":stage, "candidate":stage,
  }
  let text = doc.stringify()
  store_entry(zip, "plan.json", @utf8.encode(text[:])[:])
  store_entry(zip, "tree/", b"")
  zip
}

///|
test "ZIP stage resolution uses literal Unix spelling without extracting files" {
  let valid = fixture("tree")
  guard unpack(@zip.write(valid)) is Legacy(_) else { fail("Expected legacy plan") }
  for name in ["Tree", "../tree", "/tree", "tree/", ""] {
    let bad = @zip.write(fixture(name))
    let denied = try { ignore(unpack(bad)); false } catch { _ => true }
    assert_true(denied)
  }
}

///|
test "implied directories and portable names are checked before plan evaluation" {
  for name in ["TREE/app", "tree", "tree/NUL.txt", "tree/./file", "tree/CON /x", "tree/x.", "tree/xx\\a"] {
    let zip = fixture("tree")
    store_entry(zip, name, b"extra")
    let bytes = @zip.write(zip)
    let denied = try { ignore(unpack(bytes)); false } catch { _ => true }
    assert_true(denied)
  }
}

///|
test "ZIP entry limit includes explicit directories" {
  let zip = fixture("tree")
  for i in 0..<4094 { store_entry(zip, "tree/\{i}", b"") }
  ignore(unpack(@zip.write(zip)))
  store_entry(zip, "tree/more", b"")
  let bytes = @zip.write(zip)
  let denied = try { ignore(unpack(bytes)); false } catch { _ => true }
  assert_true(denied)
}
