// 설정. Mac 판 UserDefaults 키 이름 그대로, 데이터 폴더의 settings.json 에 저장한다.
// 패널과 설정 창이 같은 값을 보도록 저장할 때 "settings-changed" 이벤트로 알린다.
import { emit, listen } from "@tauri-apps/api/event";
import { readJSON, setSecretMode, writeJSON } from "./native";

export const DEFAULTS = {
  opacity: 1.0,
  hoverOpaque: true,
  theme: "system", // system | light | dark
  themePreset: "default",
  customBackground: "#2B2D31",
  customAccent: "#0A84FF",
  fontScale: 1.0,
  alwaysOnTop: true,
  launchAtLogin: true,
  globalHotKeyEnabled: true,
  // Tauri 단축키 문자열. Ctrl+Alt+Space 는 Claude 데스크톱 앱 빠른 입력과 겹쳐서 Ctrl+Alt+Q.
  globalHotKey: "Ctrl+Alt+Q",
  jiraBaseURL: "",
  jiraEmail: "",
  jiraRefreshMinutes: 5,
  jiraJQL: "",
  confluenceBaseURL: "",
  lastTab: "tasks",
  // 패널 위치·크기 (물리 픽셀, "x,y,w,h"). 비면 처음 자리.
  panelFrame: "",
  enabledTabs: "tasks,summary,notes",
  // 요약 / Claude 연동
  summaryHour: 18,
  summaryMinute: 0,
  summaryNotify: true,
  summaryInstructions: "",
  summaryWeekly: false,
  claudeModel: "",
  claudePath: "",
  // 비밀 정보 저장: credman(자격 증명 관리자, Mac 의 keychain 자리) | file(secrets.json)
  secretStorage: "credman",
  // PR
  prGitHubEnabled: false,
  prBitbucketEnabled: false,
  prBitbucketEmail: "",
  prBitbucketWorkspace: "",
  prBitbucketRepos: "", // "ws/repo,ws/repo2"
  prBitbucketNoWrite: false,
  prHiddenRepos: "", // JSON 배열
  prCloneRoots: "", // JSON 배열. 비면 기본 폴더
  prStaleDays: 2,
  prHideDrafts: false,
  prRefreshMinutes: 5,
  prNotifyNewReview: true,
  prNotifyApproved: true,
  prNotifyChanges: true,
  prNotifyComments: true,
  prFilter: "all", // all | github | bitbucket
  prReviewStateFilter: "",
  prReviewRepoFilter: "",
  prReviewAuthorFilter: "",
  prReviewCollapsed: false,
  prMineCollapsed: false,
  // Teleport
  tshPath: "",
  teleportAutoConnect: true,
  teleportWanted: "",
  teleportCheckSeconds: 60,
  awsSsoSession: "",
  awsSsoAutoLogin: true,
  awsSsoAutoLoginDay: "",
  awsSsoLastLogin: "",
  todoSectionCollapsed: false,
  jiraSectionCollapsed: false,
  jiraVersionFilter: "",
  jiraGroupByVersion: false,
  jiraHideDone: false,
  sortTodosByTag: true,
  notesMemoCollapsed: false,
  notesLinkCollapsed: false,
  notesLinkFilter: "all",
  notesHello: false, // Mac 판 notesTouchID 자리 (Windows Hello)
  onboardingDone: false,
  userRole: "", // developer | planner | custom (설정 도우미에서 고른 직무)
  // E2E (Aside)
  e2eEnv: "ST",
  e2eAllowPR: false,
  e2eTabIntroduced: false,
  e2eAsidePath: "",
  e2eModel: "",
  e2eMinutesPerIssue: 10,
  e2eMaxMinutes: 30,
  e2eMaxIssues: 5,
  e2eRetentionDays: 30,
  e2eIssuesCollapsed: false,
  e2eIssueScope: "assignee", // assignee(담당) | reporter(보고)
  e2eHistoryCollapsed: false,
  e2eSetupCollapsed: false,
  "e2eURL.DV": "", "e2eURL.ST": "", "e2eURL.ST2": "", "e2eURL.PR": "",
  "e2eUser.DV": "", "e2eUser.ST": "", "e2eUser.ST2": "", "e2eUser.PR": "",
};

export type Settings = typeof DEFAULTS;
export type SettingsKey = keyof Settings;

const FILE = "settings.json";
const source = Math.random().toString(36).slice(2);

export const settings: Settings = $state({ ...DEFAULTS });
let loaded = false;
let saveTimer: ReturnType<typeof setTimeout> | undefined;

/** 앱 시작 때 한 번. 다른 창의 변경도 받아 온다. */
export async function loadSettings(): Promise<void> {
  const saved = await readJSON<Partial<Settings>>(FILE, {});
  apply(saved);
  loaded = true;
  await listen<{ source: string; values: Partial<Settings> }>("settings-changed", (e) => {
    if (e.payload.source !== source) apply(e.payload.values);
  });
}

function apply(values: Partial<Settings>): void {
  for (const k of Object.keys(DEFAULTS) as SettingsKey[]) {
    if (k in values && typeof values[k] === typeof DEFAULTS[k]) {
      (settings as Record<string, unknown>)[k] = values[k];
    }
  }
  setSecretMode(settings.secretStorage);
}

/** 값 바꾸고 저장 (0.3초 모아서 한 번). */
export function setSetting<K extends SettingsKey>(key: K, value: Settings[K]): void {
  settings[key] = value;
  if (key === "secretStorage") setSecretMode(String(value));
  if (!loaded) return;
  clearTimeout(saveTimer);
  saveTimer = setTimeout(() => {
    const snapshot = { ...settings };
    // 기본값과 다른 것만 파일에 남긴다 (나중에 기본값을 바꾸면 안 건드린 사용자에게 적용되게)
    const changed = Object.fromEntries(
      Object.entries(snapshot).filter(([k, v]) => v !== DEFAULTS[k as SettingsKey]),
    );
    writeJSON(FILE, changed).catch(() => {});
    emit("settings-changed", { source, values: snapshot }).catch(() => {});
  }, 300);
}

/** 탭 순서 (Mac allTabs 와 같다). */
export const ALL_TABS = ["tasks", "summary", "notes", "pr", "e2e", "teleport"];

/** 켜진 탭 id (Mac TabConfig.enabled 와 같은 규칙: all 순서, 모르는 id 무시, 비면 첫 탭). */
export function enabledTabs(raw: string, all: string[]): string[] {
  const wanted = new Set(raw.split(",").map((s) => s.trim()));
  const r = all.filter((id) => wanted.has(id));
  return r.length ? r : all.slice(0, 1);
}

/** 탭 토글. 마지막 하나는 끌 수 없다. */
export function toggledTabs(id: string, raw: string, all: string[]): string {
  const cur = enabledTabs(raw, all);
  if (!all.includes(id)) return raw;
  const next = new Set(cur);
  if (next.has(id)) {
    if (cur.length === 1) return raw;
    next.delete(id);
  } else next.add(id);
  return all.filter((x) => next.has(x)).join(",");
}

/** 환경별 설정 키 (Mac SettingsKey.e2eURL·e2eUser). */
export const e2eURLKey = (env: string) => `e2eURL.${env}` as SettingsKey;
export const e2eUserKey = (env: string) => `e2eUser.${env}` as SettingsKey;
