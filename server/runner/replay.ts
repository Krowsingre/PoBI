// Pure part of the game runner: turns database rows into ownership, using the rules engine.
import { Game } from "../../engine/src/engine.ts";
import { monthKey } from "../../engine/src/time.ts";

export interface PlayerRow { id: string; team: string | null }
export interface RatingRow {
  player_id: string; place_id: string; verdict: "plateIt" | "breakIt"; stars: number;
  counted_at: string;
}
export interface CheckInRow { player_id: string; place_id: string; checked_at: string }
/** closed_at: when the place was confirmed closed or replaced (D23). */
export interface PlaceRow { id: string; area: string; closed_at?: string | null }

export interface PlaceHold {
  team: string;
  area: string;
  /** The owner's check-ins over the last 30 days: a thief needs 3x this (1 if 0). */
  defense: number;
  /** Other teams' check-ins here this month, by team. */
  challengers: Record<string, number>;
}

export interface TeamStanding { team: string; month: string; ratings: number; areas: number }

export interface CounterplateStanding { status: string; multiplier: number; battle_ends_at: string | null }

/** Where an area stands this month, for the Home tab's "Make a Difference Nearby". */
export interface AreaStanding {
  area: string;
  owner: string | null;
  /** This month's new ratings by team. */
  ratings: Record<string, number>;
  /** Set while an early turnover holds the area: the team it was taken from. */
  previous_owner: string | null;
  counterplate: Record<string, CounterplateStanding> | null;
}

export interface Ownership {
  areas: Map<string, string>;
  places: Map<string, PlaceHold>;
  teams: TeamStanding[];
  standings: AreaStanding[];
  /** Why some rows didn't count, by reason. */
  skipped: Record<string, number>;
}

type Event =
  | { kind: "rate"; at: number; row: RatingRow }
  | { kind: "checkIn"; at: number; row: CheckInRow }
  | { kind: "close"; at: number; id: string };

export function replay(
  players: PlayerRow[], ratings: RatingRow[], checkIns: CheckInRow[], places: PlaceRow[], now: number,
): Ownership {
  const events: Event[] = [
    ...ratings.map((row): Event => ({ kind: "rate", at: Date.parse(row.counted_at), row })),
    ...checkIns.map((row): Event => ({ kind: "checkIn", at: Date.parse(row.checked_at), row })),
    ...places.filter((p) => p.closed_at).map((p): Event => ({ kind: "close", at: Date.parse(p.closed_at!), id: p.id })),
  ];
  // Ratings, then check-ins, then closings at the same instant, so a check-in can follow its rating.
  const order = { rate: 0, checkIn: 1, close: 2 };
  events.sort((a, b) => a.at - b.at || order[a.kind] - order[b.kind]);

  const skipped: Record<string, number> = {};
  const skip = (reason: string) => { skipped[reason] = (skipped[reason] ?? 0) + 1; };

  const start = events.length ? Math.min(events[0].at, now) : now;
  const game = new Game(start);
  for (const p of players) if (p.team) game.addPlayer(p.id, p.team);
  for (const place of places) game.addEstablishment(place.id, place.area);

  for (const e of events) {
    if (e.at > now) { skip("in_future"); continue; }
    if (e.kind === "close") { game.closeEstablishment(e.id, e.at); continue; }
    const result = e.kind === "rate"
      ? game.rate(e.row.player_id, e.row.place_id, e.row.verdict === "plateIt" ? "plate" : "break",
                  e.row.stars as 1 | 2 | 3, e.at)
      : game.checkIn(e.row.player_id, e.row.place_id, e.at);
    if (!result.ok) skip(`${e.kind}:${result.reason}`);
  }
  game.advanceTo(now);

  const areas = new Map<string, string>();
  for (const area of game.areas.values()) if (area.owner) areas.set(area.id, area.owner);
  const month = monthKey(now, game.config.timeZone);
  const owned = new Map<string, PlaceHold>();
  for (const est of game.establishments.values()) {
    if (!est.owner) continue;
    const challengers: Record<string, number> = {};
    for (const t of game.config.teams) {
      if (t === est.owner) continue;
      const n = game.config.challengerWindow === "month"
        ? game.checkInsInMonth(t, est.id, month)
        : game.checkInsInWindow(t, est.id, now, game.config.ownerDefenseWindowDays);
      if (n > 0) challengers[t] = n;
    }
    owned.set(est.id, {
      team: est.owner, area: est.areaId, challengers,
      defense: game.checkInsInWindow(est.owner, est.id, now, game.config.ownerDefenseWindowDays),
    });
  }

  const totals = new Map<string, number>(game.config.teams.map((t) => [t, 0]));
  const standings: AreaStanding[] = [];
  for (const area of game.areas.values()) {
    const ratings: Record<string, number> = {};
    for (const [t, list] of game.newRatingsInArea(area.id, month)) {
      if (list.length === 0) continue;
      ratings[t] = list.length;
      totals.set(t, (totals.get(t) ?? 0) + list.length);
    }
    let counterplate: Record<string, CounterplateStanding> | null = null;
    for (const cp of game.counterplates) {
      if (cp.areaId !== area.id || !["voting", "battle", "won"].includes(cp.status)) continue;
      counterplate ??= {};
      counterplate[cp.team] = {
        status: cp.status,
        multiplier: game.ladder(cp),
        battle_ends_at: cp.battleEndsAt === null ? null : new Date(cp.battleEndsAt).toISOString(),
      };
    }
    if (!area.owner && Object.keys(ratings).length === 0 && !counterplate) continue;
    standings.push({
      area: area.id, owner: area.owner, ratings, counterplate,
      previous_owner: area.earlyTurnover?.previousOwner ?? null,
    });
  }
  const teams = game.config.teams.map((team) => ({
    team, month, ratings: totals.get(team) ?? 0,
    areas: [...areas.values()].filter((t) => t === team).length,
  }));
  return { areas, places: owned, teams, standings, skipped };
}
