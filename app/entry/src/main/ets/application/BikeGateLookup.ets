import type { ParkingFix } from './BikeParkingGate';
import { dataEpoch, EXPIRED, inForeground } from '../storage/RetentionClock';
import { withOnlineAccess } from './PrivacyGate';
import { mapCommon, petalMaps, site } from '@kit.MapKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Point } from '@trip/planner-core';
import { distanceM } from '@trip/planner-core/src/location';
import { SystemLocation } from '../adapters/SystemLocation';
import { HuaweiMapKitAdapter } from '../adapters/HuaweiMapKitAdapter';
import { appContext } from '../config/AppContext';
import { gateAtStation, normalizeGateLabel, stationBaseName } from './BikeGateNames';

export interface BikeGateOption { label: string; distanceM: number }
export interface BikeGateMark { spot: ParkingFix; options: BikeGateOption[]; lookupFailed: boolean }

// Only street gates around the parking spot. A very distant station must never lend its number here.
const NEARBY_METERS = 450;
const STATION_METERS = 600;

function valid(point: Point): boolean {
  return point.system === 'GCJ02' && Number.isFinite(point.lat) && Number.isFinite(point.lng) &&
    Math.abs(point.lat) <= 90 && Math.abs(point.lng) <= 180;
}

function isEntranceType(types?: string[]): boolean {
  return !types?.length || types.some(t => t === 'SUBWAY_ENTRANCE' || t === 'STATION_ENTRANCE_EXIT' ||
    t === 'STATION_ENTRANCE' || t === 'STATION_EXIT');
}

function optionsFor(station: Point, spot: Point, sites: site.Site[]): BikeGateOption[] {
  const nearest = new Map<string, number>();
  const add = (label: string, location?: mapCommon.LatLng): void => {
    if (!label || !location) return;
    const p: Point = { id: '', name: label, lat: location.latitude, lng: location.longitude, system: 'GCJ02' };
    if (!valid(p) || distanceM(p, station) > STATION_METERS) return;
    const meters = Math.round(distanceM(spot, p));
    const old = nearest.get(label);
    if (meters <= NEARBY_METERS && (old === undefined || meters < old)) nearest.set(label, meters);
  };
  const stationName = stationBaseName(station.name);
  for (const item of sites) {
    const name = item.name ?? '';
    const types = item.poi?.poiTypes;
    const parentStation = types?.includes('SUBWAY') || (!types?.length && /(?:地铁|站)/.test(name));
    if (parentStation && stationName && stationBaseName(name) === stationName && item.poi?.childNodes) {
      for (const child of item.poi.childNodes) {
        const childName = child.name ?? '';
        // On a station parent the provider supplies the relationship even when a child has a bare exit label.
        if (!isEntranceType(child.poiTypes) || (!child.poiTypes?.length && !/(?:口|口[)）])$/.test(childName))) continue;
        add(gateAtStation(childName, station.name) || normalizeGateLabel(childName), child.location);
      }
    }
    if (isEntranceType(types)) add(gateAtStation(name, station.name), item.location);
  }
  const options: BikeGateOption[] = [];
  nearest.forEach((distanceM: number, label: string) => { options.push({ label, distanceM }); });
  return options.sort((a: BikeGateOption, b: BikeGateOption) => a.distanceM - b.distanceM || a.label.localeCompare(b.label));
}

export async function nearbyBikeGates(station: Point, spot: Point): Promise<BikeGateOption[]> {
  if (!valid(spot) || !valid(station) || !stationBaseName(station.name) ||
    distanceM(spot, station) > STATION_METERS + NEARBY_METERS) return [];
  const epoch = dataEpoch();
  const params: site.NearbySearchParams = { language: 'zh-CN', location: { latitude: spot.lat, longitude: spot.lng },
    radius: NEARBY_METERS, poiTypes: ['SUBWAY_ENTRANCE', 'SUBWAY'], pageSize: 20, sortRule: site.SortRule.DISTANCE };
  try {
    const result = await withOnlineAccess(() => site.nearbySearch(appContext.get(), params));
    const options = optionsFor(station, spot, result.sites ?? []);
    if (options.length) return options;
  } catch (error) {
    if ((error as BusinessError).code !== 1002603001) throw error as Error;
  }
  if (dataEpoch() !== epoch) throw new Error(EXPIRED);
  const query: site.SearchByTextParams = { language: 'zh-CN', query: stationBaseName(station.name) + '地铁站',
    location: params.location, radius: NEARBY_METERS, pageSize: 20 };
  try {
    const result = await withOnlineAccess(() => site.searchByText(appContext.get(), query));
    return optionsFor(station, spot, result.sites ?? []);
  } catch (error) {
    if ((error as BusinessError).code === 1002603001) return [];
    throw error as Error;
  }
}

/** Called only by the "mark here" action. The caller saves the mark only after parking is confirmed. */
export function markBikeParkingSpot(station: Point): Promise<BikeGateMark> {
  return withOnlineAccess(() => locateParkingSpot(station));
}

async function locateParkingSpot(station: Point): Promise<BikeGateMark> {
  const context = appContext.get();
  const epoch = dataEpoch();
  const location = await SystemLocation.getCurrentLocation(context);
  if (epoch !== dataEpoch()) throw new Error(EXPIRED);
  const conversion = await new HuaweiMapKitAdapter(context).normalize(location, 'GCJ02');
  if (epoch !== dataEpoch()) throw new Error(EXPIRED);
  const spot: ParkingFix = { capturedAtMs: location.capturedAtMs,
    accuracyM: location.accuracyM, id: 'bike-mark-' + Date.now().toString(), name: '电瓶车停放位置',
    lat: conversion.output.lat, lng: conversion.output.lng, system: 'GCJ02' };
  if (!valid(spot) || conversion.output.system !== 'GCJ02') throw new Error('定位未取得有效停车坐标，可手动填写站口');
  if (distanceM(spot, station) > STATION_METERS + NEARBY_METERS) throw new Error('当前位置离这座车站较远，请在车旁重试或手动填写站口');
  try {
    const options = await nearbyBikeGates(station, spot);
    if (epoch !== dataEpoch()) throw new Error(EXPIRED);
    return { spot, options, lookupFailed: false };
  } catch (_) {
    if (epoch !== dataEpoch()) throw new Error(EXPIRED);
    return { spot, options: [], lookupFailed: true };
  }
}

/** Display the saved point; step progress is unchanged. */
export async function viewBikeParkingSpot(spot: Point,
  stillVisible: () => boolean = (): boolean => true): Promise<void> {
  if (!valid(spot)) throw new Error('停车位置无效');
  const generation = dataEpoch();
  await withOnlineAccess(() => {
    if (!stillVisible() || !inForeground() || generation !== dataEpoch()) throw new Error(EXPIRED);
    return petalMaps.openMapPoiDetail(appContext.get(), { destinationPosition: { latitude: spot.lat, longitude: spot.lng },
      destinationName: '电瓶车停放位置', coordinateType: mapCommon.CoordinateType.GCJ02 });
  });
}
