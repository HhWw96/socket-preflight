///|
extern "js" fn milliseconds() -> Double =
  #| ()=>performance.now()

///|
/// Time ZIP processing separately from process launch, downloads and disk I/O.
/// Validate outcomes on every iteration. Report the raw samples and median.
fn measure_packages(data : Bytes) -> Json raise {
  let release = @zip.read_all(data[:])
  let bad = content(release, "samples/debian-bad.zip")
  let fixed = content(release, "samples/debian-rebuilt.zip")
  let pause = content(release, "samples/debian-pause.zip")
  let archive = @zip.read_all(fixed[:])
  let target = "ssh.socket"
  let stats : Map[String, Json] = Map([])
  for
    task in [
      "zip_read", "zip_write", "bundle_read", "compare_repairs", "compare_strategy",
    ] {
    let samples : Array[Double] = []
    for trial in 0..<12 {
      let start = milliseconds()
      match task {
        "zip_read" => {
          let zip = @zip.read_all(fixed[:])
          expect(zip.entries().length() == archive.entries().length(), task)
        }
        "zip_write" => {
          let bytes = @zip.write(archive)
          expect(bytes.length() > 0, task)
        }
        "bundle_read" => {
          guard @bundle.read(bad) is Ok(b) && b.exit_code == 1 else {
            fail(task)
          }
        }
        "compare_repairs" => {
          guard @bundle.compare_repairs(bad, fixed, target) is Ok(r) &&
            r.status == "verified" else {
            fail(task)
          }
        }
        _ => {
          guard @bundle.compare_strategy(bad, pause, target, [
              "cockpit.socket", target,
            ])
            is Ok(r) &&
            r.status == "review_required" else {
            fail(task)
          }
        }
      }
      let elapsed = milliseconds() - start
      if trial >= 3 {
        samples.push(elapsed)
      }
    }
    let ranked = samples.copy()
    ranked.sort()
    stats[task] = {
      "median_ms": ranked[4],
      "samples_ms": @json.to_json(samples),
    }
  }
  {
    "archive_sha256": hash(data),
    "host": os_name(),
    "node": node_version(),
    "input_bytes": fixed.length(),
    "rounds": 9,
    "warmups": 3,
    "in_memory": true,
    "results": Json::object(stats),
  }
}
