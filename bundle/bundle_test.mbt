///|
test "invalid ZIP reports which side failed before comparing plans" {
  assert_true(@bundle.read(b"") is Err(_))
  guard @bundle.compare_repairs(b"broken", b"", "a.socket") is Err(reason) else {
    fail("Expected an invalid bundle")
  }
  assert_true(reason.has_prefix("original:"))
  assert_true(@bundle.compare_strategy(b"", b"", "a.socket", []) is Err(_))
}
