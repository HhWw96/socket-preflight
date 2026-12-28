///|
/// Each row describes a declared step, not a measurement of live downtime.
#derive(@json.ToJson)
pub(all) struct StrategyStep {
  stage : String
  units : Array[String]
  conflicts : Array[Conflict]
  omitted : Int32
}

///|
pub extend StrategyStep with @json.ToJson::{to_json}

///|
#derive(@json.ToJson)
pub(all) struct StrategyReport {
  version : String
  mode : String
  status : String
  exit_code : Int32
  complete : Bool
  original : Array[StrategyStep]
  proposed : Array[StrategyStep]
  affected : Array[String]
  permitted : Array[String]
  differences : Array[String]
  timeline : Array[RebindStep]
}

///|
pub extend StrategyReport with @json.ToJson::{to_json}

///|
fn strategy_steps(
  plan : DeploymentPlan,
  scans : Map[String, Report],
) -> Array[StrategyStep] {
  let steps = [StagedCheckpoint::{ name: "baseline", stage: plan.baseline, }] +
    plan.ordered()
  steps.map(p => {
    let report = analyze_group(p.stage.units, p.stage.environment)
    scans[p.name] = report
    let units = p.stage.units.map(u => u.name)
    units.sort_by(compare_ascii_paths)
    StrategyStep::{
      stage: p.name,
      units,
      conflicts: report.conflicts,
      omitted: report.conflicts_omitted,
    }
  })
}

///|
fn participants(steps : Array[StrategyStep]) -> Array[String] {
  let names : Map[String, Bool] = Map([])
  for step in steps {
    for unit in step.units {
      names[unit] = true
    }
  }
  let result = names.keys().collect()
  result.sort_by(compare_ascii_paths)
  result
}

///|
/// Precompute shapes once. Preserve repeated bindings within each service.
fn strategy_shapes(
  scans : Map[String, Report],
  temporary : String,
) -> Map[String, Array[(Environment, Array[String])]] {
  let shapes : Map[String, Array[(Environment, Array[String])]] = Map([])
  for _, scan in scans {
    guard scan.environment is Some(environment) else { continue }
    for unit in scan.units {
      let keys = endpoint_keys({ ..scan, units: [unit], }, temporary)
      let options = shapes.get(unit.name).unwrap_or([])
      options.push((environment, keys))
      shapes[unit.name] = options
    }
  }
  shapes
}

///|
/// An inherited baseline conflict is not a blocking regression under the
/// default policy. An unrelated new conflict cannot make it eligible.
fn blocks_selected(
  before : CheckpointRolloutReport,
  unit : String,
  require_clear : Bool,
) -> Bool {
  let matches = fn(result : Comparison) -> Bool {
    let conflicts = if require_clear {
      result.candidate.map_or([], scan => scan.conflicts)
    } else {
      result.new_conflicts
    }
    conflicts.any(c => c.first.unit == unit || c.second.unit == unit)
  }
  before.checkpoints.any(point => matches(point.result)) ||
  before.candidate.map_or(false, matches)
}

///|
/// An eligible alternative always returns review_required (2), never a pass.
/// Only the caller can accept the tradeoff and run a separate deployment gate.
pub fn compare_strategy(
  original : DeploymentPlan,
  proposed : DeploymentPlan,
  temporary_unit : String,
  allow_interruption : Array[String],
) -> StrategyReport {
  let before = original.evaluate()
  let after = proposed.evaluate()
  let allowed = allow_interruption.copy()
  allowed.sort_by(compare_ascii_paths)
  let mut invalid = before.exit_code == 3 ||
    after.exit_code == 3 ||
    !supported_unit_name(temporary_unit) ||
    allowed.length() > max_units
  for i, unit in allowed {
    if !supported_unit_name(unit) || (i > 0 && unit == allowed[i - 1]) {
      invalid = true
    }
  }
  let reasons : Array[String] = []
  let left_scans = Map([])
  let right_scans = Map([])
  let old : Array[StrategyStep] = if invalid {
    []
  } else {
    strategy_steps(original, left_scans)
  }
  let next : Array[StrategyStep] = if invalid {
    []
  } else {
    strategy_steps(proposed, right_scans)
  }
  let affected : Array[String] = []
  let mut covered = !invalid && before.complete && after.complete
  let mut timeline : Array[RebindStep] = []
  if !invalid {
    let names = participants(old)
    if names != participants(next) {
      reasons.push("participating services changed")
    }
    if allowed.any(name => !names.contains(name)) {
      reasons.push("unknown interruption allowance")
    }
    if original.require_clear != proposed.require_clear {
      reasons.push("policy changed")
    }
    for
      (label, a, b) in [
        ("baseline", original.baseline, proposed.baseline),
        ("candidate", original.candidate, proposed.candidate),
      ] {
      let left = left_scans[label]
      let right = right_scans[label]
      if target_changed(a.environment, b.environment) ||
        endpoint_keys(left, "") != endpoint_keys(right, "") {
        reasons.push("\{label}: different target")
      }
    }
    let shapes = strategy_shapes(left_scans, temporary_unit)
    for row in proposed.checkpoints {
      let scan = right_scans[row.name]
      for u in scan.units {
        let shape = endpoint_keys({ ..scan, units: [u], }, temporary_unit)
        if !shapes
          .get(u.name)
          .unwrap_or([])
          .any(option => {
            !target_changed(option.0, row.stage.environment) &&
            option.1 == shape
          }) {
          reasons.push(
            "\{row.name}: unrecognized binding or environment for \{u.name}",
          )
        }
      }
    }
    // Moving a phase changes the relative ordering even when both individual
    // units appear just once. Account for both the old and the new positions.
    for name in names {
      let positions = fn(rows : Array[StrategyStep]) -> Array[String] {
        let result = []
        for index, step in rows {
          if step.stage != "baseline" &&
            step.stage != "candidate" &&
            step.units.contains(name) {
            result.push("\{index}:\{step.stage}")
          }
        }
        result
      }
      if positions(old) != positions(next) {
        affected.push(name)
        if !allowed.contains(name) {
          reasons.push("interruption not permitted: \{name}")
        }
      }
    }
    if affected.is_empty() {
      reasons.push("no schedule change; use strict comparison")
    }
    if before.exit_code != 1 ||
      !blocks_selected(before, temporary_unit, original.require_clear) {
      reasons.push("no original conflict for the selected unit")
    }
    match trace_rebinds(proposed) {
      Ok(steps) => timeline = steps
      Err(message) => {
        covered = false
        reasons.push(message)
      }
    }
    if !covered {
      reasons.push("incomplete rollout or pending rebind")
    }
  }
  let (status, code) = if invalid {
    ("input_error", 3)
  } else if after.exit_code == 1 {
    ("conflict", 1)
  } else if !covered || !reasons.is_empty() {
    ("unverified", 2)
  } else {
    ("review_required", 2)
  }
  {
    version,
    mode: "strategy",
    status,
    exit_code: code,
    complete: covered,
    original: old,
    proposed: next,
    affected,
    permitted: allowed,
    differences: reasons,
    timeline,
  }
}
