///|
fn Release::command(
  self : Release,
  args : Array[String],
  code : Int32,
  tool? : String,
) -> String raise {
  let cli = tool.unwrap_or(self.entry)
  let cmd = FixedArray::makei(args.length() + 1, i => {
    if i == 0 {
      cli
    } else {
      args[i - 1]
    }
  })
  let result = invoke("node", cmd, self.root)
  if result[0] != code.to_string() {
    fail(
      args.join(" ") +
      " expected \{code}, got " +
      result[0] +
      "\n" +
      result[2] +
      result[1],
    )
  }
  result[1]
}

///|
fn Release::pack_plan(
  self : Release,
  plan : String,
  file : String,
) -> String raise {
  let path = self.root + "/" + file + ".zip"
  ignore(self.command(["package", "--plan", plan, "--output", path], 0))
  path
}

///|
fn checked_release(data : Bytes, expected : String) -> Unit raise {
  expect(
    data.length() <= 33554432 &&
    expected.length() == 64 &&
    hash(data) == expected.to_lower(),
    "Release size or SHA-256 mismatch",
  )
}

///|
fn copy_file(src : String, dest : String) -> Unit {
  write_bytes(dest, load_bytes(src))
}
