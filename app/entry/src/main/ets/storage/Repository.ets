/**
 * 唯一持久化入口（本机 Preferences）。页面与 ApplicationService 只通过这里读写。
 *
 * 持久化白名单：用户自建字段、最小行程、方案动作与指标、进度、已确认位置。
 * 供应商原始 payload 与几何（RouteLeg.geometry）默认只在会话内，落盘前剥离。
 */

import { PlanningSession, Place, PlanSet, TripContext } from '../domain/Models';
import { ActiveTrip, Profile, Progress, TripDraft, TripEvent } from '../application/Contracts';

export interface Repository {
  loadProfile(): Promise<Profile | null>;
  saveShortcut(role: 'home' | 'work', placeId: string, previousId?: string): Promise<Profile>;
  nameShortcut(role: 'home' | 'work', prior: Place, label: string, check: () => void): Promise<Place>;
  saveProfile(p: Profile, expected?: string): Promise<void>;

  observePlaces(places: Place[], check?: () => void): Promise<void>;
  loadPlace(placeId: string): Promise<Place | null>;
  loadPlaces(placeIds: string[]): Promise<Place[]>;
  savePlaces(places: Place[], check?: () => void): Promise<void>;

  loadSession(): Promise<PlanningSession | null>;
  saveSession(s: PlanningSession): Promise<void>;

  loadDraft(draftId?: string): Promise<TripDraft | null>;
  saveDraft(d: TripDraft): Promise<void>;

  saveTripContext(t: TripContext): Promise<void>;
  loadTripContext(tripId: string): Promise<TripContext | null>;

  savePlanSet(tripId: string, s: PlanSet): Promise<void>;
  loadPlanSet(tripId: string): Promise<PlanSet | null>;

  saveProgress(p: Progress, atSec: number): Promise<void>;
  loadProgress(tripId: string): Promise<Progress | null>;

  loadActiveTrip(): Promise<ActiveTrip | null>;
  saveActiveTrip(tripId: string): Promise<void>;
  clearActiveTrip(): Promise<void>;

  appendEvent(e: TripEvent): Promise<void>;
  loadEvents(): Promise<TripEvent[]>;
}
