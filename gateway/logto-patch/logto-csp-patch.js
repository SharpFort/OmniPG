#!/usr/bin/env node
/**
 * Logto OSS CSP + XFO build-time/startup patch (OmniPG)
 *
 * Patches:
 *   1) Injects LOGTO_EXTRA_FRAME_ANCESTOR into CSP frameAncestors array.
 *   2) Disables helmet frameguard in basicSecurityHeaderSettings so /oidc/*
 *      does not emit X-Frame-Options: SAMEORIGIN before /sign-in CSP applies.
 *
 * Flags:
 *   --strict : Fail (exit 1) if BUILD_DIR is missing, no valid origins exist,
 *              or either patch target is not found/matched. Required in Docker builds.
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const STRICT = process.argv.includes('--strict');
const BUILD_DIR = '/etc/logto/packages/core/build';
const extras = (process.env.LOGTO_EXTRA_FRAME_ANCESTOR || '')
  .split(/\s+/)
  .filter(Boolean);

const ORIGIN_RE = /^https?:\/\/[A-Za-z0-9._~:-]+$/;
const validOrigins = extras.filter((o) => ORIGIN_RE.test(o));
const invalidOrigins = extras.filter((o) => !ORIGIN_RE.test(o));

function failOrWarn(msg) {
  if (STRICT) {
    console.error('[logto-csp-patch] ERROR (--strict): ' + msg);
    process.exit(1);
  }
  console.warn('[logto-csp-patch] WARN: ' + msg);
}

if (invalidOrigins.length) {
  failOrWarn('invalid origin(s) ignored (must match ' + ORIGIN_RE + '): ' + invalidOrigins.join(' '));
}
if (validOrigins.length === 0) {
  failOrWarn('no valid LOGTO_EXTRA_FRAME_ANCESTOR provided');
}

const TARGET = 'frameAncestors: ["\'self\'", ...adminOrigins]';
const REPLACEMENT =
  validOrigins.length > 0
    ? 'frameAncestors: ["\'self\'", ' + validOrigins.map((o) => '"' + o + '"').join(', ') + ', ...adminOrigins]'
    : null;
const BASIC_TARGET = 'basicSecurityHeaderSettings = {';
const BASIC_REPLACEMENT = 'basicSecurityHeaderSettings = { frameguard: false,';

if (!fs.existsSync(BUILD_DIR)) {
  failOrWarn('build dir not found: ' + BUILD_DIR);
  process.exit(0);
}

const files = fs.readdirSync(BUILD_DIR).filter((f) => /^main-.+\.js$/.test(f));
if (files.length === 0) {
  failOrWarn('no main-*.js files found in ' + BUILD_DIR);
}

let cspHit = 0;
let frameguardHit = 0;
let modifiedFiles = 0;

for (const file of files) {
  const p = path.join(BUILD_DIR, file);
  let src = fs.readFileSync(p, 'utf8');
  let changed = false;

  // 1) CSP frame-ancestors
  if (REPLACEMENT !== null) {
    if (src.includes(REPLACEMENT)) {
      console.log('[logto-csp-patch] ' + file + ': frame-ancestors already patched');
      cspHit += 1;
    } else if (src.includes(TARGET)) {
      src = src.split(TARGET).join(REPLACEMENT);
      console.log('[logto-csp-patch] ' + file + ': patched frame-ancestors += ' + validOrigins.join(' '));
      changed = true;
      cspHit += 1;
    }
  }

  // 2) basicSecurityHeaderSettings.frameguard = false
  if (src.includes(BASIC_REPLACEMENT)) {
    console.log('[logto-csp-patch] ' + file + ': basic frameguard already patched');
    frameguardHit += 1;
  } else if (src.includes(BASIC_TARGET)) {
    src = src.split(BASIC_TARGET).join(BASIC_REPLACEMENT);
    console.log('[logto-csp-patch] ' + file + ': patched basic frameguard disabled');
    changed = true;
    frameguardHit += 1;
  }

  if (changed) {
    fs.writeFileSync(p, src);
    modifiedFiles += 1;
  }
}

if (STRICT) {
  if (cspHit === 0) {
    failOrWarn('frame-ancestors target not found in any main-*.js');
  }
  if (frameguardHit === 0) {
    failOrWarn('basicSecurityHeaderSettings target not found in any main-*.js');
  }
}

console.log(
  `[logto-csp-patch] OK: files=${files.length}, modified=${modifiedFiles}, cspHit=${cspHit}, frameguardHit=${frameguardHit}, strict=${STRICT}`
);
