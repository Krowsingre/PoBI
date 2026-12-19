import { test } from "node:test";
import assert from "node:assert/strict";
import { replay } from "./replay.ts";

const places = [{ id: "a", area: "X" }, { id: "b", area: "X" }];
const players = [{ id: "p1", team: "team1" }, { id: "p2", team: "team2" }];

test("a check-in claims a rated place", () => {
  const t = Date.parse("2026-11-10T15:00:00Z");
  const out = replay(players,
    [{ player_id: "p1", place_id: "a", verdict: "plateIt", stars: 2, counted_at: new Date(t).toISOString() }],
    [{ player_id: "p1", place_id: "a", checked_at: new Date(t + 60_000).toISOString() }],
    places, t + 120_000);
  assert.equal(out.places.get("a")?.team, "team1");
});

test("the area goes to the team with the most new ratings at month end", () => {
  const t = Date.parse("2026-11-10T15:00:00Z");
  const out = replay(players, [
    { player_id: "p1", place_id: "a", verdict: "plateIt", stars: 2, counted_at: new Date(t).toISOString() },
    { player_id: "p1", place_id: "b", verdict: "breakIt", stars: 1, counted_at: new Date(t + 1000).toISOString() },
    { player_id: "p2", place_id: "a", verdict: "plateIt", stars: 3, counted_at: new Date(t + 2000).toISOString() },
  ], [], places, Date.parse("2026-12-02T12:00:00Z"));
  assert.equal(out.areas.get("X"), "team1");
});

test("before month end nobody owns the area yet", () => {
  const t = Date.parse("2026-11-10T15:00:00Z");
  const out = replay(players,
    [{ player_id: "p1", place_id: "a", verdict: "plateIt", stars: 2, counted_at: new Date(t).toISOString() }],
    [], places, t + 1000);
  assert.equal(out.areas.size, 0);
});

test("rows the rules reject are counted, not fatal", () => {
  const t = Date.parse("2026-11-10T15:00:00Z");
  const out = replay(players, [],
    [{ player_id: "p1", place_id: "a", checked_at: new Date(t).toISOString() }], places, t + 1000);
  assert.equal(out.skipped["checkIn:not_rated_and_area_not_owned"], 1);
});

test("standings show this month's ratings and what a steal takes", () => {
  const t = Date.parse("2026-11-10T15:00:00Z");
  const out = replay(players, [
    { player_id: "p1", place_id: "a", verdict: "plateIt", stars: 2, counted_at: new Date(t).toISOString() },
    { player_id: "p2", place_id: "a", verdict: "plateIt", stars: 2, counted_at: new Date(t + 1000).toISOString() },
  ], [
    { player_id: "p1", place_id: "a", checked_at: new Date(t + 60_000).toISOString() },
    { player_id: "p1", place_id: "a", checked_at: new Date(t + 86_400_000).toISOString() },
    { player_id: "p2", place_id: "a", checked_at: new Date(t + 2 * 86_400_000).toISOString() },
  ], places, t + 3 * 86_400_000);
  const hold = out.places.get("a");
  assert.equal(hold?.team, "team1");
  assert.equal(hold?.defense, 2);
  assert.deepEqual(hold?.challengers, { team2: 1 });
  assert.deepEqual(out.standings.find((s) => s.area === "X")?.ratings, { team1: 1, team2: 1 });
  assert.equal(out.teams.find((s) => s.team === "team1")?.ratings, 1);
});

test("a closed place loses its owner and takes no more check-ins", () => {
  const t = Date.parse("2026-11-10T15:00:00Z");
  const iso = (ms: number) => new Date(ms).toISOString();
  const out = replay(players,
    [{ player_id: "p1", place_id: "a", verdict: "plateIt", stars: 2, counted_at: iso(t) }],
    [
      { player_id: "p1", place_id: "a", checked_at: iso(t + 60_000) },
      { player_id: "p1", place_id: "a", checked_at: iso(t + 2 * 86_400_000) },
    ],
    [{ id: "a", area: "X", closed_at: iso(t + 86_400_000) }, { id: "b", area: "X" }], t + 3 * 86_400_000);
  assert.equal(out.places.get("a"), undefined);
  assert.equal(out.skipped["checkIn:closed"], 1);
  assert.equal(out.standings.find((s) => s.area === "X")?.ratings.team1, 1, "the rating before closing still counts");
});
