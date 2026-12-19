///|
/// Each row describes a declared step, not a measurement of live downtime.
#derive(@json.ToJson)
pub(all) struct StrategyStep {
  stage : String
  units : Array[String]
  conflicts : Array[Conflict]
  omitted : Int
}

///|
pub extend StrategyStep with @json.ToJson::{to_json}

///|
#derive(@json.ToJson)
pub(all) struct StrategyReport {
  version : String
  mode : String
  status : String
  exit_code : Int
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
fn strategy_steps(plan : DeploymentPlan) -> Array[StrategyStep] {
  let steps = [StagedCheckpoint::{ name: "baseline", stage: plan.baseline }] + plan.ordered()
  steps.map(p => {
    let report = analyze_group(p.stage.units, p.stage.environment)
    let units = p.stage.units.map(u => u.name)
    units.sort_by(compare_ascii_paths)
    StrategyStep::{ stage: p.name, units, conflicts: report.conflicts, omitted: report.conflicts_omitted }
  })
}

///|
fn participants(steps : Array[StrategyStep]) -> Array[String] {
  let names : Map[String, Bool] = Map([])
  for step in steps {
    for unit in step.units { names[unit] = true }
  }
  let result = names.keys().collect()
  result.sort_by(compare_ascii_paths)
  result
}

///|
/// Only schedule changes and temporary port overrides are in scope. Compare
/// each unit separately so a missing peer cannot mask a changed bind address.
fn strategy_shape(stage : StageInput, unit : String, temporary : String) -> Array[String] {
  let report = analyze_group(stage.units.filter(u => u.name == unit), stage.environment)
  endpoint_keys(report, temporary)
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
  let mut invalid = before.exit_code == 3 || after.exit_code == 3 ||
    !supported_unit_name(temporary_unit) || allowed.length() > max_units
  for i, unit in allowed {
    if !supported_unit_name(unit) || (i > 0 && unit == allowed[i - 1]) {
      invalid = true
    }
  }
  let reasons : Array[String] = []
  let old : Array[StrategyStep] = if invalid { [] } else { strategy_steps(original) }
  let next : Array[StrategyStep] = if invalid { [] } else { strategy_steps(proposed) }
  let affected : Array[String] = []
  let mut covered = !invalid && before.complete && after.complete
  let mut timeline : Array[RebindStep] = []
  if !invalid {
    let names = participants(old)
    if names != participants(next) { reasons.push("participating services changed") }
    if allowed.any(name => !names.contains(name)) {
      reasons.push("unknown interruption allowance")
    }
    if original.require_clear != proposed.require_clear { reasons.push("policy changed") }
    for (label, a, b) in [
      ("baseline", original.baseline, proposed.baseline),
      ("candidate", original.candidate, proposed.candidate),
    ] {
      let left = analyze_group(a.units, a.environment)
      let right = analyze_group(b.units, b.environment)
      if target_changed(a.environment, b.environment) ||
        endpoint_keys(left, "") != endpoint_keys(right, "") {
        reasons.push("\{label}: different target")
      }
    }
    let scheduled = original.ordered()
    scheduled.push({ name: "baseline", stage: original.baseline })
    for row in proposed.checkpoints {
      for u in row.stage.units {
        let shape = strategy_shape(row.stage, u.name, temporary_unit)
        if !scheduled.any(item => !target_changed(item.stage.environment, row.stage.environment) &&
          item.stage.units.any(other => other.name == u.name) &&
          strategy_shape(item.stage, u.name, temporary_unit) == shape) {
          reasons.push("\{row.name}: unrecognized binding or environment for \{u.name}")
        }
      }
    }
    // Moving a phase changes the relative ordering even when both individual
    // units appear just once. Account for both the old and the new positions.
    for name in names {
      let positions = fn(rows : Array[StrategyStep]) -> Array[String] {
        let result = []
        for index, step in rows {
          if step.stage != "baseline" && step.stage != "candidate" && step.units.contains(name) {
            result.push("\{index}:\{step.stage}")
          }
        }
        result
      }
      if positions(old) != positions(next) {
        affected.push(name)
        if !allowed.contains(name) { reasons.push("interruption not permitted: \{name}") }
      }
    }
    if affected.is_empty() { reasons.push("no schedule change; use strict comparison") }
    if before.exit_code != 1 || !old.any(step =>
      step.stage != "baseline" && step.conflicts.any(c =>
        c.first.unit == temporary_unit || c.second.unit == temporary_unit)) {
      reasons.push("no original conflict for the selected unit")
    }
    match trace_rebinds(proposed) {
      Ok(steps) => timeline = steps
      Err(message) => { covered = false; reasons.push(message) }
    }
    if !covered { reasons.push("incomplete rollout or pending rebind") }
  }
  let (status, code) = if invalid { ("input_error", 3) }
    else if after.exit_code == 1 { ("conflict", 1) }
    else if !covered || !reasons.is_empty() { ("unverified", 2) }
    else { ("review_required", 2) }
  {
    version, mode: "strategy", status, exit_code: code, complete: covered,
    original: old, proposed: next, affected, permitted: allowed, differences: reasons, timeline,
  }
}
