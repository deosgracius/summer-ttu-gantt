import { describe, it, expect } from "vitest";
import {
  ownerCanon, sharedLoggedHours, memberLogged, syncLaborHours, rentalExempt,
  pDate, projectDays, calcBudget, sigOf, hpLev, hpCorrect, cmdkFuzzy,
  dashStats, overdueTasks, dueSoonTasks, inProgressCount, criticalPath,
  pwTests, validateStrongPass
} from "./logic.js";

describe("ownerCanon", () => {
  it("maps legacy Both → Shared, empty → Shared, keeps names", () => {
    expect(ownerCanon("Both")).toBe("Shared");
    expect(ownerCanon("")).toBe("Shared");
    expect(ownerCanon(null)).toBe("Shared");
    expect(ownerCanon("Deo")).toBe("Deo");
  });
});

describe("hours attribution", () => {
  const tasks = [
    { owner: "Deo", logged_hours: 10 },
    { owner: "Deo", logged_hours: 5 },
    { owner: "Cannon", logged_hours: 8 },
    { owner: "Shared", logged_hours: 12 },
    { owner: "Both", logged_hours: 4 }, // legacy shared
  ];
  const members = ["Deo", "Cannon"];

  it("sums shared (incl. legacy Both) hours", () => {
    expect(sharedLoggedHours(tasks)).toBe(16); // 12 + 4
  });

  it("member = own + even share of shared", () => {
    // Deo: 15 own + 16/2 = 23 ; Cannon: 8 own + 8 = 16
    expect(memberLogged("Deo", tasks, members)).toBe(23);
    expect(memberLogged("Cannon", tasks, members)).toBe(16);
  });

  it("sum of member actuals equals total logged (nothing lost)", () => {
    const total = tasks.reduce((s, t) => s + t.logged_hours, 0);
    const sum = members.reduce((s, m) => s + memberLogged(m, tasks, members), 0);
    expect(sum).toBeCloseTo(total, 6);
  });

  it("non-members get only own-task hours (no shared share)", () => {
    expect(memberLogged("Guest", tasks, members)).toBe(0);
  });
});

describe("rentalExempt", () => {
  it("only Software Engineering Lab is exempt", () => {
    expect(rentalExempt({ class_name: "Software Engineering Lab" })).toBe(true);
    expect(rentalExempt({ class_name: "FPGA Project Lab" })).toBe(false);
    expect(rentalExempt({ title: "Software Engineering something" })).toBe(true);
    expect(rentalExempt({})).toBe(false);
  });
});

describe("pDate / projectDays (timezone off-by-one guard)", () => {
  it("parses YYYY-MM-DD as the correct LOCAL day", () => {
    const d = pDate("2026-06-22");
    expect(d.getFullYear()).toBe(2026);
    expect(d.getMonth()).toBe(5);   // June
    expect(d.getDate()).toBe(22);   // not 21
  });
  it("computes inclusive-ish project length in days", () => {
    expect(projectDays({ start: "2026-06-01", end: "2026-08-01" })).toBe(61);
    expect(projectDays({ start: "2026-08-01", end: "2026-06-01" })).toBe(1); // guard: end<start
  });
});

describe("calcBudget", () => {
  const cfgNon = { class_name: "FPGA Project Lab" };
  const cfgSE = { class_name: "Software Engineering Lab" };
  const members = ["Deo", "Cannon"];
  const baseBudget = () => ({
    start: "2026-06-01", end: "2026-08-01", laborOhRate: 1, bizOhRate: 0,
    labor: [{ name: "Deo", rate: 18, hrsE: 100, hrsA: 0 }],
    contract: [], material: [{ a: 50, e: 80 }],
    rental: [{ name: "Scope", value: 2088, rate: 0.2 }],
  });

  it("applies labor overhead (loh) to direct labor", () => {
    const tasks = [{ owner: "Deo", logged_hours: 40 }];
    const c = calcBudget(baseBudget(), tasks, cfgNon, members);
    // DLa = 18 * 40 (synced from timeline) = 720 ; TDL = *(1+1) = 1440
    expect(c.DLa).toBe(720);
    expect(c.TDLa).toBe(1440);
    expect(c.TDLe).toBe(18 * 100 * 2); // 3600
  });

  it("includes ETRM in BOTH actual and estimate for non-exempt classes", () => {
    const c = calcBudget(baseBudget(), [], cfgNon, members);
    // 2088 * 0.002 * 61 days = 254.736
    expect(c.ETRMe).toBeCloseTo(254.736, 3);
    expect(c.ETRMa).toBeCloseTo(254.736, 3);
    expect(c.ETRMexempt).toBe(false);
  });

  it("exempts Software Engineering Lab from ETRM (raw still computed)", () => {
    const c = calcBudget(baseBudget(), [], cfgSE, members);
    expect(c.ETRMexempt).toBe(true);
    expect(c.ETRMe).toBe(0);
    expect(c.ETRMa).toBe(0);
    expect(c.ETRMeRaw).toBeCloseTo(254.736, 3); // still known internally
  });

  it("totals = subtotal + business overhead", () => {
    const b = baseBudget(); b.bizOhRate = 0.55;
    const c = calcBudget(b, [], cfgNon, members);
    expect(c.totalA).toBeCloseTo(c.subA + c.subA * 0.55, 6);
    expect(c.totalE).toBeCloseTo(c.subE * 1.55, 6);
  });

  it("syncs member labor hours from the timeline (single source of truth)", () => {
    const b = baseBudget(); b.labor[0].hrsA = 999; b.labor[0].manualA = true; // stale override
    const tasks = [{ owner: "Deo", logged_hours: 30 }];
    calcBudget(b, tasks, cfgNon, members);
    expect(b.labor[0].hrsA).toBe(30);         // overwritten from timeline
    expect(b.labor[0].manualA).toBeUndefined(); // stale flag cleared
  });
});

describe("calcBudget — contract, materials, full scenario & robustness", () => {
  const cfgNon = { class_name: "Robotic Project Lab" };
  it("includes contract labor (rate × hours) in both columns", () => {
    const b = { start: "2026-06-01", end: "2026-06-08", laborOhRate: 0, bizOhRate: 0,
      labor: [], contract: [{ rate: 40, hrsA: 3, hrsE: 10 }], material: [], rental: [] };
    const c = calcBudget(b, [], cfgNon, []);
    expect(c.TCLa).toBe(120);   // 40 × 3
    expect(c.TCLe).toBe(400);   // 40 × 10
    expect(c.totalA).toBe(120);
  });
  it("sums direct materials (actual & estimate)", () => {
    const b = { start: "2026-06-01", end: "2026-06-08", laborOhRate: 0, bizOhRate: 0,
      labor: [], contract: [], material: [{ a: 30, e: 50 }, { a: 20, e: 25 }], rental: [] };
    const c = calcBudget(b, [], cfgNon, []);
    expect(c.TDMa).toBe(50); expect(c.TDMe).toBe(75);
  });
  it("computes a full mixed budget correctly", () => {
    const members = ["A"];
    const b = { start: "2026-06-01", end: "2026-07-01", laborOhRate: 1, bizOhRate: 0.5,
      labor: [{ name: "A", rate: 20, hrsE: 100, hrsA: 0 }],
      contract: [{ rate: 50, hrsA: 2, hrsE: 4 }],
      material: [{ a: 100, e: 100 }],
      rental: [{ value: 1000, rate: 0.2 }] };
    const tasks = [{ owner: "A", logged_hours: 10 }];
    const c = calcBudget(b, tasks, cfgNon, members);
    const days = 30; const etrm = 1000 * 0.002 * days; // 60
    const subE = (20 * 100) * 2 /*TDLe*/ + (50 * 4) /*TCLe*/ + 100 /*TDMe*/ + etrm;
    expect(c.subE).toBeCloseTo(subE, 6);
    expect(c.totalE).toBeCloseTo(subE * 1.5, 6);
    expect(c.TDLa).toBe(20 * 10 * 2); // hrsA synced to 10 logged, ×(1+loh)
  });
  it("survives an empty/default budget with no lines", () => {
    const c = calcBudget({ start: "2026-06-01", end: "2026-08-01", labor: [], contract: [], material: [], rental: [] }, [], cfgNon, []);
    expect(c.totalA).toBe(0); expect(c.totalE).toBe(0); expect(c.ETRMe).toBe(0);
  });
});

describe("sigOf (order-independent change detection)", () => {
  it("is identical when tasks are reordered", () => {
    const a = { config: { x: 1 }, tasks: [{ id: "b" }, { id: "a" }, { id: "c" }] };
    const b = { config: { x: 1 }, tasks: [{ id: "c" }, { id: "a" }, { id: "b" }] };
    expect(sigOf(a)).toBe(sigOf(b));
  });
  it("differs on a real change", () => {
    const a = { config: { x: 1 }, tasks: [{ id: "a" }, { id: "b" }] };
    const b = { config: { x: 2 }, tasks: [{ id: "a" }, { id: "b" }] };
    expect(sigOf(a)).not.toBe(sigOf(b));
  });
});

describe("dashboard metrics", () => {
  const cfg = { weeks: new Array(10).fill(0).map((_, i) => ({ label: "W" + (i + 1) })), now_week: 4 };
  const members = ["Deo", "Cannon"];
  const tasks = [
    { owner: "Deo", comp: 100, w0: 0, w1: 1, logged_hours: 40 },
    { owner: "Deo", comp: 50, w0: 2, w1: 3, logged_hours: 10 },   // overdue (w1=3 < now 4), in progress
    { owner: "Cannon", comp: 0, w0: 4, w1: 5, logged_hours: 0 },  // due now/next
    { owner: "Cannon", comp: 100, w0: 1, w1: 2, logged_hours: 20 },
    { owner: "Shared", comp: 0, w0: 8, w1: 9, logged_hours: 10 },
  ];

  it("computes progress, schedule target, and hours %", () => {
    const s = dashStats(tasks, cfg, members);
    expect(s.total).toBe(5);
    expect(s.done).toBe(2);
    expect(s.avg).toBe(50);            // (100+50+0+100+0)/5
    expect(s.est).toBe(10 * 12 * 2);   // 240 expected hours
    expect(s.log).toBeCloseTo(80, 6);  // 40+10+0+20+10 all attributed
    expect(s.hPct).toBe(33);           // 80/240
    expect(s.expected).toBe(50);       // week 5 of 10 → 50%
    expect(s.onTrack).toBe(true);      // avg 50 >= 50-8
    expect(s.schedPct).toBe(50);
  });

  it("flags overdue, due-soon, and in-progress correctly", () => {
    expect(overdueTasks(tasks, 4).length).toBe(1);   // the 50% task with w1=3
    expect(dueSoonTasks(tasks, 4).map(t => t.owner)).toEqual(["Cannon"]); // w1 in [4,5]
    expect(inProgressCount(tasks)).toBe(1);          // the 50% one
  });

  it("handles an empty project without dividing by zero", () => {
    const s = dashStats([], { weeks: [], now_week: 0 }, []);
    expect(s.avg).toBe(0); expect(s.hPct).toBe(0); expect(s.tw).toBe(1);
  });
});

describe("fuzzy matching", () => {
  it("hpLev computes bounded edit distance", () => {
    expect(hpLev("budget", "budget", 2)).toBe(0);
    expect(hpLev("buget", "budget", 2)).toBe(1);
    expect(hpLev("passcde", "passcode", 2)).toBe(1);
    expect(hpLev("xxxxxx", "budget", 2)).toBe(3); // capped at max+1
  });
  it("hpCorrect maps typos/inflections to nearest vocab", () => {
    const vocab = ["budget", "passcode", "delete", "task", "member"];
    const df = Object.fromEntries(vocab.map(v => [v, 1]));
    expect(hpCorrect("buget", vocab, df)).toBe("budget");
    expect(hpCorrect("passcde", vocab, df)).toBe("passcode");
    expect(hpCorrect("deleted", vocab, df)).toBe("delete");
    expect(hpCorrect("budget", vocab, df)).toBe("budget"); // known → unchanged
    expect(hpCorrect("zzz", vocab, df)).toBe("zzz");       // too short → unchanged
  });
  it("cmdkFuzzy ranks substring > subsequence > miss", () => {
    expect(cmdkFuzzy("Go to Budget", "budget")).toBeGreaterThan(cmdkFuzzy("Go to Budget", "gtb"));
    expect(cmdkFuzzy("Go to Budget", "gtb")).toBe(20);
    expect(cmdkFuzzy("Go to Budget", "xyz")).toBe(-1);
  });
});

describe("criticalPath", () => {
  const T = (id, w0, w1, deps = []) => ({ id, w0, w1, deps });
  it("returns empty when there are no dependencies", () => {
    const { path } = criticalPath([T("a", 0, 3), T("b", 0, 1)]);
    expect([...path]).toEqual([]);
  });
  it("finds the longest dependency chain by duration, ignoring unconnected tasks", () => {
    // a(2wk) → b(3wk) → c(1wk)  vs  a → d(1wk); plus isolated x
    const list = [T("a", 0, 1), T("b", 0, 2, ["a"]), T("c", 0, 0, ["b"]), T("d", 0, 0, ["a"]), T("x", 0, 5)];
    const { path, ef } = criticalPath(list);
    expect(ef.a).toBe(2); expect(ef.b).toBe(5); expect(ef.c).toBe(6);
    expect([...path].sort()).toEqual(["a", "b", "c"]);   // the schedule-driving chain
    expect(path.has("x")).toBe(false);
  });
  it("picks the heavier of two competing chains to the same sink", () => {
    // long: a(1)→b(1)→sink ; short: c(4)→sink. c's chain finishes later.
    const list = [T("a", 0, 0), T("b", 0, 0, ["a"]), T("c", 0, 3), T("sink", 0, 0, ["b", "c"])];
    const { path } = criticalPath(list);
    expect(path.has("c")).toBe(true);
    expect(path.has("sink")).toBe(true);
    expect(path.has("a")).toBe(false);
  });
  it("is cycle-safe (does not infinite-loop on a → b → a)", () => {
    const list = [T("a", 0, 0, ["b"]), T("b", 0, 0, ["a"])];
    expect(() => criticalPath(list)).not.toThrow();
  });
});

describe("strong-passcode policy", () => {
  it("accepts a passcode with 8+ chars, a capital, a number and a symbol", () => {
    for (const p of ["Summer2026!", "Aa1!aaaa", "MyTeam#42x", "Group9$Lab1"]) {
      expect(validateStrongPass(p).ok).toBe(true);
    }
  });
  it("rejects passcodes missing any single requirement, and names what's missing", () => {
    expect(validateStrongPass("summer2026!").ok).toBe(false);   // no capital
    expect(validateStrongPass("summer2026!").msg).toMatch(/capital/);
    expect(validateStrongPass("SUMMER2026!").ok).toBe(true);     // all-caps still passes (lowercase not required)
    expect(validateStrongPass("Summerpass!").ok).toBe(false);    // no number
    expect(validateStrongPass("Summerpass!").msg).toMatch(/number/);
    expect(validateStrongPass("Summer2026").ok).toBe(false);     // no symbol
    expect(validateStrongPass("Summer2026").msg).toMatch(/symbol/);
    expect(validateStrongPass("Aa1!").ok).toBe(false);           // too short
    expect(validateStrongPass("Aa1!").msg).toMatch(/8\+/);
  });
  it("lists every missing requirement at once for a weak passcode", () => {
    const r = validateStrongPass("abc");
    expect(r.ok).toBe(false);
    expect(r.msg).toMatch(/8\+/); expect(r.msg).toMatch(/capital/);
    expect(r.msg).toMatch(/number/); expect(r.msg).toMatch(/symbol/);
  });
  it("treats empty / null as failing all checks without throwing", () => {
    expect(validateStrongPass("").ok).toBe(false);
    expect(pwTests(null)).toEqual({ len: false, upper: false, num: false, sym: false });
  });
  it("counts underscore and space as symbols (non-alphanumeric)", () => {
    expect(pwTests("Summer_2026").sym).toBe(true);
    expect(pwTests("Summer 2026a").sym).toBe(true);
  });
});
