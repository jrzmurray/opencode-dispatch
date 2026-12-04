#!/usr/bin/env node
/** Shared remote project selector — id, name, canonical path, or basename.
 *
 * Both the dispatcher (review roots its session at the project) and the
 * launcher (task/bulk create a worktree from it) interpret --project through
 * this module, so a selector means the same thing in every mode.
 * Requires an OpenCode v2 server (project API).
 */

import pathPosix from "node:path/posix";
import { pathToFileURL } from "node:url";

import { OpenCodeClient } from "./opencode-server.mjs";

export function projectPath(project) {
  return project?.canonical || project?.directory || project?.worktree || project?.root || "";
}

export function sameRemotePath(left, right) {
  return Boolean(left && right && pathPosix.normalize(left) === pathPosix.normalize(right));
}

export function selectRemoteProject(projects, selector) {
  const byIdOrName = projects.filter((project) => project.id === selector || project.name === selector);
  if (byIdOrName.length === 1) return byIdOrName[0];
  if (byIdOrName.length > 1) {
    throw new Error(`remote project selector "${selector}" matches multiple projects; use a project ID or canonical path`);
  }
  const isPath = pathPosix.isAbsolute(selector);
  const matches = projects.filter((project) => {
    const canonical = projectPath(project);
    return isPath
      ? sameRemotePath(canonical, selector)
      : Boolean(canonical && pathPosix.basename(canonical) === selector);
  });
  if (matches.length === 0) {
    const available = projects.map((project) => `${project.name ? `${project.name} (` : ""}${project.id || "?"}${project.name ? ")" : ""}: ${projectPath(project) || "<no canonical path>"}`).join("; ");
    throw new Error(`remote project "${selector}" was not found. Available projects: ${available || "none"}`);
  }
  if (matches.length > 1) throw new Error(`remote project selector "${selector}" is ambiguous; use --project with a project ID or canonical path`);
  return matches[0];
}

export async function resolveProjectPath(server, selector) {
  const client = new OpenCodeClient({ baseUrl: server });
  const project = selectRemoteProject(await client.listProjects(), selector);
  const canonical = projectPath(project);
  if (!canonical || !pathPosix.isAbsolute(canonical)) {
    throw new Error(`project "${selector}" has no absolute canonical path on the server`);
  }
  return canonical;
}

function readFlag(name) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 ? process.argv[index + 1] : undefined;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const server = readFlag("server") || process.env.OPENCODE_SERVER_URL;
  const selector = readFlag("selector") || readFlag("project");
  if (!server || !selector) {
    console.error("usage: node project-select.mjs --server <url> --selector <id|name|path>");
    process.exit(2);
  }
  try {
    process.stdout.write(`${await resolveProjectPath(server, selector)}\n`);
  } catch (error) {
    console.error(`project-select: ${error?.message || String(error)}`);
    process.exit(1);
  }
}
