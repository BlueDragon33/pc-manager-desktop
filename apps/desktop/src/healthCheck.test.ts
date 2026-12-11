import { beforeEach, describe, expect, it, vi } from "vitest";

import {
  isHealthReport,
  projectHealthReport,
  loadLatestHealthReport,
  saveLatestHealthReport,
  type HealthReport,
} from "./healthCheck";

const report: HealthReport = {
  scanId: "health-1-test",
  collectedAtEpochMs: 1,
  score: 90,
  supportedCategories: 2,
  totalCategories: 5,
  coveragePercent: 40,
  categoryResults: [],
  findings: [],
  inventoryWarnings: [],
};

describe("health report persistence", () => {
  beforeEach(() => {
    const store = new Map<string, string>();
    vi.stubGlobal("localStorage", {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => store.set(key, value),
    });
  });

  it("restores a valid completed report", () => {
    saveLatestHealthReport(report);
    expect(loadLatestHealthReport()).toEqual(report);
  });

  it("rejects malformed persisted data", () => {
    globalThis.localStorage.setItem(
      "pc-manager.health.latest.v1",
      '{"bad":true}',
    );
    expect(loadLatestHealthReport()).toBeNull();
  });

  it("validates the minimum report shape", () => {
    expect(isHealthReport(report)).toBe(true);
    expect(isHealthReport({ scanId: "missing-fields" })).toBe(false);
  });
});

describe("local redacted health export", () => {
  it("preserves coverage and severity but removes arbitrary strings and actions", () => {
    const source: HealthReport = {
      ...report,
      scanId: "private-scan",
      categoryResults: [
        {
          category: "storage",
          status: "attention",
          score: 60,
          summary: "private-summary",
        },
        {
          category: "performance",
          status: "good",
          score: 100,
          summary: "private-summary",
        },
        ...(["security", "updates", "privacy"] as const).map((category) => ({
          category,
          status: "unavailable" as const,
          score: null,
          summary: "private-summary",
        })),
      ],
      findings: [
        {
          id: "private-path",
          category: "storage",
          severity: "warning",
          risk: "medium",
          title: "private-title",
          description: "private-description",
          evidence: "private-evidence",
          recommendedAction: "private-action",
          actionAvailable: true,
          reversible: false,
        },
      ],
      inventoryWarnings: [
        { source: "private-provider", message: "private-error" },
      ],
    };
    const exported = projectHealthReport(source);
    expect(exported.exportSchema).toBe("pc-manager.health-report.redacted/v1");
    expect(exported.coveragePercent).toBe(40);
    expect(exported.categoryResults[2]?.status).toBe("unavailable");
    expect(exported.findings[0]?.severity).toBe("warning");
    expect(exported.inventoryWarnings).toHaveLength(1);
    expect(JSON.stringify(exported)).not.toContain("private-");
    expect(exported.findings[0]).not.toHaveProperty("actionAvailable");
  });
});
