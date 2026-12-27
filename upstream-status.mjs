#!/usr/bin/env node
// Keeps one issue, "上游动态", that always shows what upstream is doing and
// whether the patches of this repository still fit it. upstream-status.yml runs
// this about once an hour.
//
// Two steps, so that the one that reads upstream's code has no token:
//
//   node upstream-status.mjs check --upstream <dir> --out <file>
//     Applies the patches to a checkout of upstream's development branch, with
//     its history, and writes down what happened and the latest commits.
//
//   node upstream-status.mjs report --upstream <dir> --in <file> [--dry-run]
//     Looks up the releases, rewrites the issue's text and, only when something
//     changed, adds a comment. Rewriting the text notifies nobody; a comment
//     does. A comment is written when
//       - a patch stops fitting upstream's code, or fits again;
//       - a new 5K version is on the update channel, or could not be built.
//     --dry-run prints both instead.
//
// What the last run saw is kept in a comment at the top of the issue's text,
// which readers do not see. Only an issue opened by the workflow itself counts,
// because anybody can open one with the same title. Closing the issue turns
// this off; reopening it turns it on again.
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const TITLE = "上游动态";
const AUTHOR = "github-actions[bot]";
const UPSTREAM = process.env.UPSTREAM_REPO || "kunkundi/crossdesk";
const REPO = process.env.GITHUB_REPOSITORY || "carey-hu/crossdesk-5k";
const UPDATE_HOST = process.env.UPDATE_HOST || "";
const RUN_URL = process.env.GITHUB_RUN_ID ? `https://github.com/${REPO}/actions/runs/${process.env.GITHUB_RUN_ID}` : "";
const TAG = /^v\d+(?:\.\d+){1,3}(?:-\d+){0,2}$/;
const MAX_COMMITS = 15;

// The patches in the order of the table: the name the scripts use, a short
// name, and what it does. Without a required one the build fails; without
// another the installers are published and lack it.
const PATCHES = [
  { id: "5k", name: "5K 画质", what: "远程画面最高 5120×2880（上游最高 4K）", required: true },
  { id: "hidpi", name: "无头 Mac 的 Retina", what: "没接显示器的 Mac 也有 Retina 分辨率" },
  { id: "follow5k", name: "跟随窗口到 5K", what: "Mac 分辨率跟随控制窗口时，上限从 4K 提到 5K" },
  { id: "ipswitch", name: "IP 直连时换服务器", what: "通过 IP 连进去也能换服务器、确认旧 ID" },
  { id: "ipmenu", name: "IP 直连时的服务器菜单", what: "设置页里的服务器菜单可以点" },
  { id: "iponly", name: "默认只用 IP 直连", what: "装好或更新后默认不登录 ID 服务器，设置里可以改回" },
  { id: "channel", name: "自己的更新通道", what: "从本仓库的更新站点检查和下载更新", required: true },
];
const patchName = (id) => PATCHES.find((patch) => patch.id === id)?.name ?? id;

const here = dirname(fileURLToPath(import.meta.url));

function fail(message) {
  console.error(`upstream-status: ${message}`);
  process.exit(1);
}

// --- check ---------------------------------------------------------------------

function git(dir, ...args) {
  // Neither step passes its token on.
  const { GH_TOKEN, GITHUB_TOKEN, ...env } = process.env;
  const run = spawnSync("git", ["-C", dir, ...args], { encoding: "utf8", maxBuffer: 256 * 1024 ** 2, env });
  if (run.status !== 0) throw new Error(`git ${args[0]} failed: ${(run.stderr || String(run.error)).trim()}`);
  return run.stdout;
}

// Commits of a range, newest first, with the files each one touches. Merges are
// left out: the commits they bring in are in the list themselves.
function commitsIn(dir, range) {
  const text = git(dir, "log", "--no-merges", "--no-renames", "--name-only", "-z", "--format=%x1e%H%x1f%cI%x1f%s%x1f", range);
  return text.split("\x1e").slice(1).map((record) => {
    const [sha, date, subject, files = ""] = record.split("\x1f");
    return { sha, date, subject, files: files.split("\0").map((file) => file.trim()).filter(Boolean) };
  });
}

function runPatch(script, args) {
  const shell = process.env.POWERSHELL || "pwsh";
  const run = spawnSync(shell, ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", join(here, script), ...args], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 ** 2,
  });
  if (run.error) throw run.error; // no PowerShell: that says nothing about the patches
  const output = `${run.stdout}\n${run.stderr}`.replace(/\x1b\[[0-9;]*m/g, "");
  console.log(output.trim());
  return { ok: run.status === 0, output };
}

// What became of each patch: "ok", "skipped", "failed", "unneeded" (upstream
// does not have the feature yet) or "unknown" (the script stopped before it).
function readResults(five, app) {
  const results = { "5k": five.ok ? "ok" : "failed" };
  const files = {};
  const reasons = {};
  for (const [, id] of app.output.matchAll(/already patched \(([\w-]+)\)/g)) results[id] = "ok";
  for (const [, id, path] of app.output.matchAll(/patched \(([\w-]+)\): (\S+)/g)) {
    results[id] = "ok";
    (files[id] ??= []).push(path);
  }
  for (const [, id, reason] of app.output.matchAll(/skipped '([\w-]+)': (?!upstream changed the code it edits)(.+)/g)) {
    results[id] = "skipped";
    reasons[id] = reason.trim();
  }
  if (!app.ok) results.channel = "failed";
  for (const { id } of PATCHES) {
    if (results[id]) continue;
    if (id === "ipmenu" && results.ipswitch === "skipped") results[id] = "skipped"; // goes only with ipswitch
    else results[id] = id === "follow5k" && app.ok ? "unneeded" : "unknown";
  }
  return { results, files, reasons };
}

function check({ upstream, out }) {
  const head = { sha: git(upstream, "rev-parse", "HEAD").trim(), date: git(upstream, "log", "-1", "--format=%cI").trim() };
  // The patches change the files, so the history is read first; it does not matter to git log.
  const five = runPatch("patch-5k.ps1", ["-MiniRtcDir", join(upstream, "deps/submodules/minirtc")]);
  // Any host will do here: the point is that upstream's hosts are found.
  const app = runPatch("patch-app.ps1", ["-SourceDir", upstream, "-UpdateHost", "update.example.com"]);
  writeFileSync(out, JSON.stringify({ at: new Date().toISOString(), head, ...readResults(five, app) }, null, 2));
}

// --- report --------------------------------------------------------------------

async function request(url, { method = "GET", body, headers = {} } = {}) {
  for (let attempt = 1; ; attempt++) {
    let problem;
    try {
      const response = await fetch(url, { method, headers, body: body && JSON.stringify(body), signal: AbortSignal.timeout(30_000) });
      if (response.ok) return await response.json();
      problem = new Error(`${method} ${url}: ${response.status} ${(await response.text()).slice(0, 300)}`);
      if (response.status < 500) attempt = Infinity;
    } catch (error) {
      problem = error;
    }
    // Only reading is repeated: a comment must not be written twice.
    if (method !== "GET" || attempt >= 4) throw problem;
    await new Promise((resolve) => setTimeout(resolve, attempt * 5_000));
  }
}

function github(path, options = {}) {
  const headers = { Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "upstream-status" };
  if (process.env.GH_TOKEN) headers.Authorization = `Bearer ${process.env.GH_TOKEN}`;
  return request(`https://api.github.com/${path}`, { ...options, headers });
}

// The same choice as "Resolve upstream release" in build.yml.
async function latestUpstreamRelease() {
  const releases = await github(`repos/${UPSTREAM}/releases?per_page=30`);
  const [latest] = releases
    .filter((release) => !release.draft && !release.prerelease && TAG.test(release.tag_name))
    .sort((a, b) => b.published_at.localeCompare(a.published_at));
  if (!latest) throw new Error("upstream has no release with a version tag");
  return { tag: latest.tag_name, date: latest.published_at };
}

// The version on the update channel, which is what the machines are offered,
// and the patches its release says it lacks.
async function publishedVersion() {
  let tag;
  if (UPDATE_HOST) {
    const manifest = await request(`https://${UPDATE_HOST}/version.json`);
    tag = `v${manifest.latest_version}`;
  } else {
    tag = (await github(`repos/${REPO}/releases/latest`)).tag_name.replace(/-5k$/, "");
  }
  if (!TAG.test(tag)) throw new Error("the published version is not a version tag");
  const release = await github(`repos/${REPO}/releases/tags/${tag}-5k`);
  const lacks = /\nNot applied to this build, because[^\n]*: ([\w,-]+)\.\s*$/.exec((release.body ?? "").replace(/\r/g, ""));
  return { tag, date: release.published_at, lacks: lacks ? lacks[1].split(",") : [] };
}

// A republish adds a fourth number: v1.7.11.1-2-20261215 is upstream's v1.7.11-2-20261215.
const isBuildOf = (tag, upstreamTag) => tag === upstreamTag || tag.replace(/^(v\d+\.\d+\.\d+)\.\d+/, "$1") === upstreamTag;

async function lastBuildFailure() {
  const { workflow_runs: runs } = await github(`repos/${REPO}/actions/workflows/build.yml/runs?status=completed&per_page=1`);
  return runs[0] && ["failure", "timed_out", "startup_failure"].includes(runs[0].conclusion) ? runs[0].html_url : "";
}

async function findIssues() {
  const own = [];
  for (let page = 1; page <= 10; page++) {
    const issues = await github(
      `repos/${REPO}/issues?state=all&creator=${encodeURIComponent(AUTHOR)}&sort=created&direction=asc&per_page=100&page=${page}`);
    own.push(...issues.filter((issue) => issue.user?.login === AUTHOR && !issue.pull_request));
    if (issues.length < 100) break;
  }
  return {
    status: own.filter((issue) => issue.title === TITLE).pop(),
    alarms: own.filter((issue) => issue.title !== TITLE && issue.state === "open"),
  };
}

// --- the text ------------------------------------------------------------------

const clock = new Intl.DateTimeFormat("zh-CN", {
  timeZone: "Asia/Shanghai", month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
});
function time(date) {
  const part = Object.fromEntries(clock.formatToParts(new Date(date)).map(({ type, value }) => [type, value]));
  return `${part.month}月${part.day}日 ${part.hour}:${part.minute}`;
}

// Upstream's words, shown as they are: no formatting, no links, no mentions of
// people or of this repository's issues.
function plain(text) {
  return text.replace(/[\x00-\x1f\x7f]/g, " ").slice(0, 160)
    .replace(/&/g, "&amp;").replace(/</g, "&lt;")
    .replace(/[\\`*_{}[\]()>|~!]/g, "\\$&")
    .replace(/[@#]/g, "$&\u200b").replace(/:\/\//g, ":\u200b//").replace(/www\./gi, "www\u200b.").trim();
}

const KINDS = { feat: "新功能", fix: "修复", ui: "界面", refactor: "整理代码", perf: "性能", docs: "文档", ci: "构建", build: "构建", test: "测试", chore: "杂项" };

function commitLine(commit, files) {
  const subject = commit.subject.replace(/(?:[,，]?\s*(?:refs?|closes|fixes)?\s*#\d+)+\s*$/i, "");
  const kind = /^\[?(\w+)\]?(?:\([^)]*\))?:?\s+/.exec(subject);
  const known = kind && Object.hasOwn(KINDS, kind[1].toLowerCase());
  const text = known ? `**${KINDS[kind[1].toLowerCase()]}** ${plain(subject.slice(kind[0].length))}` : plain(subject);
  const touched = touchedPatches(commit, files);
  const mark = touched.length ? ` 🔧 ${touched.map(patchName).join("、")}` : "";
  return `- ${time(commit.date)} ${text}（[${commit.sha.slice(0, 7)}](https://github.com/${UPSTREAM}/commit/${commit.sha})）${mark}`;
}

const touchedPatches = (commit, files) =>
  Object.keys(files).filter((id) => files[id].some((path) => commit.files.includes(path)));

const isGood = (result) => result === "ok" || result === "unneeded";
const isBad = (result) => result === "skipped" || result === "failed";

function resultText(id, result) {
  if (result === "ok") return "✅ 能打上";
  if (result === "unneeded") return "➖ 上游还没有这项功能，不需要";
  if (result === "unknown") return "❓ 这次没查出来";
  return PATCHES.find((patch) => patch.id === id)?.required ? "❌ 打不上，上游发版后会构建失败" : "⚠️ 打不上，上游发版后会缺这一项";
}

function patchRows(results) {
  const extra = Object.keys(results).filter((id) => !PATCHES.some((patch) => patch.id === id));
  return [...PATCHES, ...extra.map((id) => ({ id, name: id, what: "" }))]
    .map(({ id, name, what }) => `| ${name} | ${what} | ${resultText(id, results[id])} |`);
}

function writeBody({ found, commits, release, published, failedBuild, alarms, files, state }) {
  const { results, reasons, head } = found;
  const bad = Object.keys(results).filter((id) => isBad(results[id]));
  const current = isBuildOf(published.tag, release.tag);
  const lacks = published.lacks.length ? `，缺少补丁：${published.lacks.map(patchName).join("、")}` : "，补丁齐全";
  const behind = failedBuild ? `❌ 还没跟上，[构建失败](${failedBuild})` : "⏳ 还没跟上，构建中或等待下一次每小时检查";

  const summary = [
    current ? "✅ 5K 版已跟上上游最新正式版。" : failedBuild ? "❌ 上游发了新版，但 5K 版构建失败。" : "⏳ 上游发了新版，5K 版还没构建好。",
    bad.length ? `⚠️ ${bad.length} 个补丁打不上上游正在开发的代码：${bad.map(patchName).join("、")}。已发布的版本不受影响。`
      : Object.values(results).includes("unknown") ? "❓ 有补丁这次没查出来，见下表。" : "✅ 所有补丁都能打上上游正在开发的代码。",
  ];
  const touching = commits.filter((commit) => touchedPatches(commit, files).length);
  const older = touching.filter((commit) => commits.indexOf(commit) >= MAX_COMMITS).slice(0, 40);
  const why = bad.filter((id) => reasons[id]).map((id) => `${id}: ${reasons[id].replace(/`/g, "'").slice(0, 300)}`);

  return [
    `<!-- upstream-status ${JSON.stringify(state).replace(/--/g, "\\u002d\\u002d")} -->`,
    ...summary.map((line) => `### ${line}`), "",
    `最后检查：**${time(found.at)}**（北京时间），大约每小时一次${RUN_URL ? `。[这次检查的记录](${RUN_URL})` : ""}。`, "",
    "## 正式版", "",
    "| | 版本 | 发布时间 | 状态 |", "| --- | --- | --- | --- |",
    `| 上游 | [${release.tag}](https://github.com/${UPSTREAM}/releases/tag/${release.tag}) | ${time(release.date)} | |`,
    `| 5K 版 | [${published.tag}](https://github.com/${REPO}/releases/tag/${published.tag}-5k) | ${time(published.date)} | ${current ? `✅ 已跟上${lacks}` : behind} |`, "",
    "## 补丁能不能打上上游正在开发的代码", "",
    "| 补丁 | 作用 | 状态 |", "| --- | --- | --- |", ...patchRows(results), "",
    `用的是上游 ${time(head.date)} 的代码（[${head.sha.slice(0, 7)}](https://github.com/${UPSTREAM}/commit/${head.sha})）。只检查能不能打上，编译是否通过要等正式构建。`, "",
    ...(why.length ? ["<details><summary>打不上的原因（给修补丁的人看）</summary>", "", "```", ...why, "```", "", "</details>", ""] : []),
    "## 上游正在开发的改动", "",
    commits.length
      ? `${release.tag} 之后，上游又提交了 **${commits.length}** 次，还没有发版；其中 ${touching.length} 次改到了补丁要用的文件（标 🔧，后面是相关的补丁）。最近的${commits.length > MAX_COMMITS ? ` ${MAX_COMMITS} 次` : ""}：`
      : `${release.tag} 之后还没有新的提交。`, "",
    ...commits.slice(0, MAX_COMMITS).map((commit) => commitLine(commit, files)), "",
    ...(older.length ? [`<details><summary>更早的、改到补丁相关文件的提交（${older.length} 次）</summary>`, "", ...older.map((commit) => commitLine(commit, files)), "", "</details>", ""] : []),
    ...(alarms.length ? ["## 还开着的报警", "", ...alarms.map((issue) => `- #${issue.number}`), ""] : []),
    "---",
    "这里的内容自动更新，更新时不发通知；补丁状态变化，或者 5K 版发布、构建失败时，会在下面留言。不想要了，关闭这个 Issue 就停止更新，重新打开就继续。",
  ].join("\n");
}

function readState(body) {
  const found = /^<!-- upstream-status (\{.*\}) -->/.exec(body ?? "");
  try {
    return found ? JSON.parse(found[1]) : null;
  } catch {
    return null;
  }
}

// What changed since the last run, as the text of a comment; "" for nothing.
function writeNews({ before, results, files, release, published, failedBuild, upstream, head }) {
  const news = [];
  const ids = Object.keys(results);
  const broken = ids.filter((id) => isBad(results[id]) && isGood(before.results?.[id]));
  const fixed = ids.filter((id) => isGood(results[id]) && isBad(before.results?.[id]));
  if (broken.length) {
    news.push("**上游改了代码，下面的补丁打不上了：**", "", ...broken.map((id) => `- ${patchName(id)}：${resultText(id, results[id])}`), "",
      "已发布的版本和你的机器不受影响，要在上游发版之前更新补丁。", "");
    let suspects = [];
    try {
      suspects = commitsIn(upstream, `${before.head}..${head.sha}`).filter((commit) =>
        touchedPatches(commit, files).some((id) => broken.includes(id)));
    } catch (error) {
      console.log(`cannot list the commits since the last run: ${error.message}`); // upstream rewrote its branch
    }
    if (suspects.length) news.push("上次检查之后，改到相关文件的提交：", "", ...suspects.slice(0, 10).map((commit) => commitLine(commit, files)), "");
  }
  if (fixed.length) news.push("**下面的补丁又能打上了：**", "", ...fixed.map((id) => `- ✅ ${patchName(id)}`), "");
  if (before.published && before.published !== published.tag) {
    const lacks = published.lacks.map(patchName).join("、");
    news.push(`**5K 版 [${published.tag}](https://github.com/${REPO}/releases/tag/${published.tag}-5k) 已经发布。** ${lacks ? `⚠️ 缺少补丁：${lacks}。` : "✅ 补丁齐全。"}装了 5K 版的机器会收到更新提示。`, "");
  }
  if (failedBuild && !isBuildOf(published.tag, release.tag) && before.failed !== release.tag) {
    news.push(`**❌ 上游发布了 ${release.tag}，但 5K 版[构建失败](${failedBuild})。** 你的机器不会收到这一版，修好补丁后会重新构建。`, "");
  }
  return news.length ? [`@${REPO.split("/")[0]}`, "", ...news].join("\n").trim() : "";
}

async function report({ upstream, in: input, dryRun, previous }) {
  const found = JSON.parse(readFileSync(input, "utf8"));
  const [release, published, issues] = await Promise.all([latestUpstreamRelease(), publishedVersion(), findIssues()]);
  const issue = issues.status;
  if (issue?.state === "closed") {
    console.log(`::notice::Issue #${issue.number} is closed, so it is not updated. Reopen it to go on.`);
    return;
  }
  const failedBuild = isBuildOf(published.tag, release.tag) ? "" : await lastBuildFailure();
  const before = previous ? JSON.parse(readFileSync(previous, "utf8")) : readState(issue?.body);

  const { results, head } = found;
  // A patch that does not fit names no files: keep the ones it used to change.
  const files = { ...before?.files, ...found.files };
  const commits = commitsIn(upstream, `refs/tags/${release.tag}..${head.sha}`);
  const state = {
    head: head.sha,
    // An unknown result says nothing: the next run compares with the one before.
    results: Object.fromEntries(Object.entries(results).map(([id, result]) => [id, result === "unknown" ? before?.results?.[id] ?? result : result])),
    files,
    published: published.tag,
    failed: failedBuild ? release.tag : "",
  };
  const body = writeBody({ found, commits, release, published, failedBuild, alarms: issues.alarms, files, state });
  const news = before ? writeNews({ before, results, files, release, published, failedBuild, upstream, head }) : "";

  if (dryRun) {
    console.log(`=== ${issue ? `update #${issue.number}` : "create"} ===\n${body}\n=== comment ===\n${news || "(none)"}`);
    return;
  }
  if (!issue) {
    const created = await github(`repos/${REPO}/issues`, { method: "POST", body: { title: TITLE, body } });
    console.log(`created ${created.html_url}`);
    return;
  }
  // The comment first: if the second call fails, the next run says it again
  // rather than never.
  if (news) console.log(`commented: ${(await github(`repos/${REPO}/issues/${issue.number}/comments`, { method: "POST", body: { body: news } })).html_url}`);
  await github(`repos/${REPO}/issues/${issue.number}`, { method: "PATCH", body: { body } });
  console.log(`updated ${issue.html_url}`);
}

// --- arguments -----------------------------------------------------------------

const [step, ...rest] = process.argv.slice(2);
const options = {};
for (let i = 0; i < rest.length; i++) {
  if (rest[i] === "--dry-run") options.dryRun = true;
  // --previous: a file with the state of an earlier run, to try out comments.
  else if (["--upstream", "--out", "--in", "--previous"].includes(rest[i]) && rest[i + 1]) options[rest[i].slice(2)] = rest[++i];
  else fail(`unknown argument ${rest[i]}`);
}
if (!options.upstream || !existsSync(options.upstream)) fail("--upstream must be a checkout of upstream");
try {
  if (step === "check" && options.out) check(options);
  else if (step === "report" && options.in) await report(options);
  else fail("usage: upstream-status.mjs check|report, see the top of this file");
} catch (error) {
  fail(error.stack ?? String(error));
}
