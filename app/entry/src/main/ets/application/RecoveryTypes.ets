import { Place, Vehicle, VehicleKind } from '../domain/Models';

export type VehicleFact = 'pendingPickup' | 'withPerson' | 'atGoal' | 'parked' | 'unknown';
export type TaskFact = 'pending' | 'done' | 'unknown';
export interface RecoveryVehicle {
  id: string;
  kind: VehicleKind;
  status: VehicleFact;
  confirmedAtMs?: number;
  parkingId?: string;
  note?: string;
  noteAtMs?: number;
  point?: Place;
  reference?: Place;
  gate?: string;
  goal?: Place;
}
export interface RecoverySnapshot {
  revision: string;
  tripId?: string;
  completed?: boolean;
  state: 'empty' | 'live' | 'needsReview' | 'ended' | 'blocked';
  reason: string;
  task: TaskFact;
  confirmedAtMs?: number;
  vehicles: RecoveryVehicle[];
  missing: string[];
  canPlan: boolean;
  legacy?: boolean;
  legacyStep?: number;
  stepIndex?: number;
  hasProgress?: boolean;
  expiresAtMs?: number;
  origin?: Place;
  errand?: Place;
  personGoal?: Place;
}
export interface RecoveryEdit {
  vehicleId?: string;
  status?: VehicleFact;
  task?: TaskFact;
  note?: string; // empty deletes this note
  placeId?: string; // empty marks the actual position unknown
}
export interface RemainingInput {
  originId: string;
  personGoalId: string;
  errandId?: string;
  vehicles: Vehicle[]; // exclude unchanged vehicles already at goal
}
