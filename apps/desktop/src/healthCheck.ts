import { invoke } from "@tauri-apps/api/core";

export type HealthCategory =
  "storage" | "performance" | "security" | "updates" | "privacy";

export type HealthStatus = "good" | "attention" | "critical" | "unavailable";
export type HealthSeverity = "info" | "warning" | "critical";
export type RiskLevel = "none" | "low" | "medium" | "high";

export interface HealthFinding {
  id: string;
  category: HealthCategory;
  title: string;
  description: string;
  evidence: string;
  severity: HealthSeverity;
  risk: RiskLevel;
  recommendedAction: string;
  actionAvailable: boolean;
  reversible: boolean;
}

export interface HealthCategoryResult {
  category: HealthCategory;
  status: HealthStatus;
  score: number | null;
  summary: string;
}

export interface HealthReport {
  scanId: string;
  collectedAtEpochMs: number;
  score: number | null;
  supportedCategories: number;
  totalCategories: number;
  coveragePercent: number;
  categoryResults: HealthCategoryResult[];
  findings: HealthFinding[];
  inventoryWarnings: Array<{
    source: string;
    message: string;
  }>;
}

const LATEST_REPORT_KEY = "pc-manager.health.latest.v1";

export async function runHealthCheck(): Promise<HealthReport> {
  return invoke<HealthReport>("run_health_check");
}

export function loadLatestHealthReport(): HealthReport | null {
  const raw = globalThis.localStorage.getItem(LATEST_REPORT_KEY);
  if (!raw) {
    return null;
  }

  try {
    const parsed: unknown = JSON.parse(raw);
    return isHealthReport(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

export function saveLatestHealthReport(report: HealthReport): void {
  globalThis.localStorage.setItem(LATEST_REPORT_KEY, JSON.stringify(report));
}

export function formatHealthCategory(category: HealthCategory): string {
  return category[0].toUpperCase() + category.slice(1);
}

export function isHealthReport(value: unknown): value is HealthReport {
  if (typeof value !== "object" || value === null) {
    return false;
  }

  const candidate = value as Partial<HealthReport>;

  return (
    typeof candidate.scanId === "string" &&
    typeof candidate.collectedAtEpochMs === "number" &&
    (typeof candidate.score === "number" || candidate.score === null) &&
    typeof candidate.supportedCategories === "number" &&
    typeof candidate.totalCategories === "number" &&
    typeof candidate.coveragePercent === "number" &&
    Array.isArray(candidate.categoryResults) &&
    Array.isArray(candidate.findings) &&
    Array.isArray(candidate.inventoryWarnings)
  );
}

export function projectHealthReport(report: HealthReport) {
  return {
    exportSchema: "pc-manager.health-report.redacted/v1",
    scanId: `local-health-${report.collectedAtEpochMs}`,
    collectedAtEpochMs: report.collectedAtEpochMs,
    score: report.score,
    supportedCategories: report.supportedCategories,
    totalCategories: report.totalCategories,
    coveragePercent: report.coveragePercent,
    categoryResults: report.categoryResults.map((item) => ({
      category: item.category,
      status: item.status,
      score: item.score,
      summary: "See original report in PC Manager.",
    })),
    findings: report.findings.map((item, index) => ({
      id: `export-finding-${index + 1}`,
      category: item.category,
      severity: item.severity,
      evidence: "Redacted; see original report in PC Manager.",
    })),
    inventoryWarnings: report.inventoryWarnings.map(() => ({
      source: "redacted",
      message: "Provider warning; see original report in PC Manager.",
    })),
  };
}

export function downloadRedactedHealthReport(report: HealthReport): void {
  const json = JSON.stringify(projectHealthReport(report), null, 2);
  if (new TextEncoder().encode(json).byteLength > 1024 * 1024) {
    throw new Error("Report exceeds the local export size limit.");
  }
  const url = URL.createObjectURL(
    new Blob([json], { type: "application/json" }),
  );
  const link = document.createElement("a");
  link.href = url;
  link.download = "pc-manager-health-redacted.json";
  try {
    document.body.append(link);
    link.click();
  } finally {
    link.remove();
    // Keep the object URL alive while the WebView handles the download.
    globalThis.setTimeout(() => URL.revokeObjectURL(url), 60_000);
  }
}
