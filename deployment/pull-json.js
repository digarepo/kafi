#!/usr/bin/env node
// pull-json.js — JSON parsing helper for pull-deploy.sh
// Runs on the cPanel account's Node.js (v24+). No dependencies.
//
// Usage:
//   node pull-json.js field <json-file|-> <dotted.path>   print one field
//   node pull-json.js artifacts <json-file|->             print "id name" lines
//   node pull-json.js runs <json-file|->                  print "id head_sha" lines
//   node pull-json.js manifest <file>                     print key=value lines
//
// Exit 0 on success, 1 on any parse/lookup failure. Output goes to stdout
// only — errors to stderr.

'use strict';

const fs = require('fs');

function readInput(path) {
  try {
    return fs.readFileSync(path === '-' ? 0 : path, 'utf8');
  } catch (err) {
    console.error(`pull-json: cannot read ${path}: ${err.message}`);
    process.exit(1);
  }
}

function parse(text) {
  try {
    return JSON.parse(text);
  } catch (err) {
    console.error(`pull-json: invalid JSON: ${err.message}`);
    process.exit(1);
  }
}

function out(value) {
  if (value === undefined || value === null) process.exit(1);
  console.log(value);
}

const [, , command, file, ...rest] = process.argv;

if (!command || !file) {
  console.error('usage: pull-json.js <field|artifacts|runs|manifest> <file|-> [path]');
  process.exit(2);
}

const data = parse(readInput(file));

switch (command) {
  case 'field': {
    const path = rest[0];
    if (!path) {
      console.error('field requires a dotted path');
      process.exit(2);
    }
    const value = path.split('.').reduce((o, k) => (o == null ? o : o[k]), data);
    out(value);
    break;
  }

  case 'artifacts': {
    const list = Array.isArray(data.artifacts) ? data.artifacts : [];
    for (const a of list) {
      if (a && a.id != null && typeof a.name === 'string') {
        console.log(`${a.id} ${a.name}`);
      }
    }
    break;
  }

  case 'runs': {
    const list = Array.isArray(data.workflow_runs) ? data.workflow_runs : [];
    for (const r of list) {
      if (r && r.id != null && typeof r.head_sha === 'string') {
        console.log(`${r.id} ${r.head_sha}`);
      }
    }
    break;
  }

  case 'manifest': {
    // Emit shell-evaluable key=value pairs. Values are validated to be
    // simple scalars so nothing executable can leak into the shell.
    const scalar = (v) =>
      typeof v === 'string' || typeof v === 'number' ? String(v) : '';
    const safe = (v) => scalar(v).replace(/[^A-Za-z0-9._\/+-]/g, '');
    console.log(`formatVersion=${safe(data.formatVersion)}`);
    console.log(`environment=${safe(data.environment)}`);
    console.log(`repository=${safe(data.repository)}`);
    console.log(`sha=${safe(data.sha)}`);
    console.log(`ref=${safe(data.ref)}`);
    console.log(`builtAt=${safe(data.builtAt)}`);
    const pkgs = data.packages && typeof data.packages === 'object' ? data.packages : {};
    for (const name of ['web', 'admin', 'api']) {
      const p = pkgs[name] || {};
      console.log(`${name}_file=${safe(p.file)}`);
      console.log(`${name}_sha256=${safe(p.sha256)}`);
    }
    break;
  }

  default:
    console.error(`unknown command: ${command}`);
    process.exit(2);
}
