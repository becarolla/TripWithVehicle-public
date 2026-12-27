import { JourneyPlan, PositionState } from './contracts';
import { PlannedJourney } from './JourneyService';
import { auditJourney } from './auditJourney';
import { expandJourney, JourneyInstruction } from './expandJourney';

/** Serializable application progress. Only explicit user completion advances a step. */
export interface JourneyExecution {
  version: 2;
  plan: JourneyPlan;
  steps: JourneyInstruction[];
  nextStepIndex: number;
  state: PositionState;
  done: boolean;
}

export function beginJourney(journey: PlannedJourney, planId: string): JourneyExecution {
  const plan = journey.result.plans.find(p => p.id === planId);
  if (!plan || plan.status !== 'ready') throw new Error('方案需完成实际停车点确认后才能开始');
  const audit = auditJourney(journey.input, journey.candidates, plan);
  if (!audit.passed) throw new Error('方案未通过人车行程审查');
  const steps = expandJourney(plan);
  return JSON.parse(JSON.stringify({ version: 2, plan, steps, nextStepIndex: 0,
    state: plan.initialState, done: steps.length === 0 }));
}

export function currentInstruction(execution: JourneyExecution): JourneyInstruction | undefined {
  return execution.done ? undefined : execution.steps[execution.nextStepIndex];
}

/** Returns a new snapshot for local storage; never writes the user's vehicle profile itself. */
export function completeCurrentInstruction(execution: JourneyExecution): JourneyExecution {
  const next: JourneyExecution = JSON.parse(JSON.stringify(execution));
  const step = currentInstruction(next);
  if (!step) return next;
  next.state.personPointId = step.to.id;
  if ((step.kind === 'drive' || step.kind === 'ebike') && step.vehicleId !== undefined) {
    next.state.vehiclePointIds[step.vehicleId] = step.to.id;
  }
  if (step.kind === 'errand') next.state.phase = 'return';
  next.nextStepIndex++;
  const following = next.steps[next.nextStepIndex];
  if (!following || following.parentActionIndex !== step.parentActionIndex) {
    const snapshot = next.plan.actionStates[step.parentActionIndex];
    next.state = { phase: snapshot.phase, personPointId: snapshot.personPointId,
      vehiclePointIds: { ...snapshot.vehiclePointIds } };
  }
  next.done = next.nextStepIndex === next.steps.length;
  return next;
}
