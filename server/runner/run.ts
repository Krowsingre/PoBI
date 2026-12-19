// Game runner: reads ratings and check-ins from Supabase, replays them through the
// rules engine (engine/), and writes area and place owners back for the app's map.
// Runs on a schedule from .github/workflows/runner.yml with the service role key.
import { cellToBoundary, cellToLatLng } from "h3-js";
import { replay, type CheckInRow, type PlaceRow, type PlayerRow, type RatingRow } from "./replay.ts";

const base = process.env.SUPABASE_URL!.replace(/\/$/, "");
const key = process.env.SUPABASE_SERVICE_ROLE_KEY!;
const headers = { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" };

async function getAll<T>(path: string): Promise<T[]> {
  const out: T[] = [];
  for (let from = 0; ; from += 1000) {
    const res = await fetch(`${base}/rest/v1/${path}`, {
      headers: { ...headers, Range: `${from}-${from + 999}` },
    });
    if (!res.ok) throw new Error(`GET ${path.split("?")[0]}: HTTP ${res.status} ${await res.text()}`);
    const page = (await res.json()) as T[];
    out.push(...page);
    if (page.length < 1000) return out;
  }
}

async function send(method: string, path: string, body?: unknown): Promise<void> {
  const res = await fetch(`${base}/rest/v1/${path}`, {
    method, headers: { ...headers, Prefer: "return=minimal" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!res.ok) throw new Error(`${method} ${path.split("?")[0]}: HTTP ${res.status} ${await res.text()}`);
}

const now = Date.now();
const players = await getAll<PlayerRow>("players?select=id,team");
const ratings = await getAll<RatingRow>(
  // Delivery ratings show in a place's ratings but don't count toward territory.
  "ratings?select=player_id,place_id,verdict,stars,counted_at&counted_at=not.is.null&rejected=is.false&delivery=is.false&order=counted_at",
);
const checkIns = await getAll<CheckInRow>("check_ins?select=player_id,place_id,checked_at&order=checked_at");

const ids = [...new Set([...ratings, ...checkIns].map((r) => r.place_id))];
const places: PlaceRow[] = [];
for (let i = 0; i < ids.length; i += 150) {
  const list = ids.slice(i, i + 150).map((id) => `"${id}"`).join(",");
  places.push(...(await getAll<PlaceRow>(`places?select=id,area,closed_at&id=in.(${list})`)));
}

const result = replay(players, ratings, checkIns, places, now);

const areaRows = [...result.areas].map(([area, team]) => ({
  area, team, boundary: cellToBoundary(area).map(([lat, lon]) => [round(lat), round(lon)]),
}));
const placeRows = [...result.places].map(([place_id, v]) => ({ place_id, ...v }));
const standingRows = result.standings.map((s) => {
  const [lat, lon] = cellToLatLng(s.area);
  return { ...s, latitude: round(lat), longitude: round(lon) };
});

// Swap in the new result (owners and the Home tab's standings) in one transaction (see replace_owners in the migrations).
await send("POST", "rpc/replace_owners", {
  areas: areaRows, places: placeRows,
  run: { ratings: ratings.length, check_ins: checkIns.length, skipped: result.skipped },
  teams: result.teams, standings: standingRows,
});

// Receipt photos are kept 30 days after review, so a player can contest it, then deleted (D20).
// A rating settled without a review (a revisit cleared its missing photo) counts from counted_at.
const cutoff = new Date(now - 30 * 24 * 60 * 60 * 1000).toISOString();
const expired = await getAll<{ id: string; player_id: string }>(
  `ratings?select=id,player_id&receipt_photo=is.true&photo_deleted_at=is.null` +
  `&or=(reviewed_at.lt.${cutoff},and(reviewed_at.is.null,counted_at.lt.${cutoff}))`,
);
for (const r of expired) {
  const res = await fetch(`${base}/storage/v1/object/receipts/${r.player_id}/${r.id}.jpg`, { method: "DELETE", headers });
  if (!res.ok && res.status !== 404 && res.status !== 400) {
    throw new Error(`Deleting a receipt photo: HTTP ${res.status} ${await res.text()}`);
  }
  await send("PATCH", `ratings?id=eq.${r.id}`, { photo_deleted_at: new Date().toISOString() });
}
// Storefront photos for place reports go the same way, 30 days after the report is decided.
const oldReports = await getAll<{ id: string; player_id: string }>(
  `place_reports?select=id,player_id&photo=is.true&photo_deleted_at=is.null&decided_at=lt.${cutoff}`,
);
for (const r of oldReports) {
  const res = await fetch(`${base}/storage/v1/object/place-photos/${r.player_id}/${r.id}.jpg`, { method: "DELETE", headers });
  if (!res.ok && res.status !== 404 && res.status !== 400) {
    throw new Error(`Deleting a place photo: HTTP ${res.status} ${await res.text()}`);
  }
  await send("PATCH", `place_reports?id=eq.${r.id}`, { photo_deleted_at: new Date().toISOString() });
}
if (oldReports.length) console.log(`Deleted ${oldReports.length} place report photos decided over 30 days ago.`);
if (expired.length) console.log(`Deleted ${expired.length} receipt photos reviewed over 30 days ago.`);

console.log(`Replayed ${ratings.length} ratings and ${checkIns.length} check-ins from ${players.length} players.`);
console.log(`Owned: ${areaRows.length} areas, ${placeRows.length} places. Skipped: ${JSON.stringify(result.skipped)}`);

function round(x: number): number {
  return Math.round(x * 1e6) / 1e6;
}
