import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { registerHooks } from 'node:module';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

// Allow Node 24 native TS execution to resolve extensionless relative imports (matching tsconfig CommonJS)
registerHooks({
  resolve(specifier, context, nextResolve) {
    if ((specifier.startsWith('./') || specifier.startsWith('../')) && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + '.ts', context.parentURL);
      if (fs.existsSync(fileURLToPath(candidate))) {
        return { url: pathToFileURL(fileURLToPath(candidate)).href, shortCircuit: true };
      }
    }
    return nextResolve(specifier, context);
  }
});

// Node 24 executes TypeScript source modules directly via built-in type stripping!
const {
  hiraganaToRomaji,
  katakanaToHiragana,
  parseKuroshiroFuriganaHTML,
  splitOkurigana
} = await import('../src/main/furigana-service.ts');
const { TimedSubtitleQueue } = await import('../src/main/timed-subtitle-queue.ts');
const {
  cleanLLMOutput,
  phoneticOverlapRatio,
  quickOfflineNormalize,
  selectStableSingleLine
} = await import('../src/main/subtitle-refiner.ts');
const { cleanWhisperHallucinations, encodeWav16kMono, SpeechChunkSegmenter } = await import('../src/main/asr-engine.ts');
const { exportLinesToSRT, parseSRTOrVTT } = await import('../src/main/srt-utils.ts');
const {
  SETTINGS_BACKUP_FILENAME,
  SETTINGS_FILENAME,
  SETTINGS_SCHEMA_VERSION,
  SettingsStore,
  migrateSettingsPayload
} = await import('../src/main/settings-store.ts');
const {
  APP_UNINSTALL_GUID,
  SETUP_FILENAME_X64,
  UNINSTALL_FULL_CLEAN_ARG,
  buildUninstallArgs,
  compareSemver,
  computeFileSha256,
  extractAssetSha256,
  isApprovedReleaseDownloadURL,
  isApprovedReleasesPageURL,
  isRunningFromTempOrDownloads,
  parseSha256Text,
  resolveAppManagedPaths
} = await import('../src/main/app-management.ts');

test('Furigana okurigana splitter matches macOS AniSub accuracy (5/5 cases)', () => {
  const fmt = (segs) => segs.map((s) => (s.hiragana ? `${s.surface}[${s.hiragana}]` : s.surface)).join('');

  assert.equal(fmt(splitOkurigana('食べる', 'たべる')), '食[た]べる');
  assert.equal(fmt(splitOkurigana('お帰りなさい', 'おかえりなさい')), 'お帰[かえ]りなさい');
  assert.equal(fmt(splitOkurigana('音楽', 'おんがく')), '音楽[おんがく]');
  assert.equal(fmt(splitOkurigana('ありがとう', 'ありがとう')), 'ありがとう');
  assert.equal(
    fmt(parseKuroshiroFuriganaHTML('<ruby>音楽<rp>(</rp><rt>おんがく</rt><rp>)</rp></ruby>を<ruby>聴<rp>(</rp><rt>き</rt><rp>)</rp></ruby>く')),
    '音楽[おんがく]を聴[き]く'
  );
  assert.equal(katakanaToHiragana('インターネット'), 'いんたーねっと');
  assert.equal(hiraganaToRomaji('きっさてん'), 'kissaten');
});

test('TimedSubtitleQueue eliminates rapid flip-flopping and keeps entries strictly non-overlapping', () => {
  const q = new TimedSubtitleQueue();
  const mk = (id, text, isFinal = false) => ({
    id,
    timestampMs: Date.now(),
    originalText: text,
    rubySegments: [],
    fullHiragana: '',
    fullRomaji: '',
    isFinal
  });

  // Exact scenario from user's Frieren recording: full sentence vs truncated tail
  const id1 = q.upsertStreaming('a', 100.0, 103.5, mk('a', '途中で挫折する魔法使いが大半だ'), 100.5);
  const id2 = q.upsertStreaming('b', 100.4, 104.0, mk('b', '魔法使いが大半だ'), 100.8);

  // Must merge into the existing fuller entry rather than spawning a competing duplicate!
  assert.equal(id2, id1);
  assert.equal(q.pendingCount, 1);
  assert.equal(q.activeLine(101.0)?.originalText, '途中で挫折する魔法使いが大半だ');

  // Adding a genuinely new sentence cleanly caps prior entry without overlap
  q.upsertStreaming('c', 102.5, 105.5, mk('c', '気長に取り組むことだね。', true), 102.6);
  assert.equal(q.pendingCount, 2);
  assert.equal(q.activeLine(102.0)?.originalText, '途中で挫折する魔法使いが大半だ');
  assert.equal(q.activeLine(103.0)?.originalText, '気長に取り組むことだね。');

  // Pause shifting moves all timestamps cleanly
  q.shiftTimestamps(5.0);
  assert.equal(q.activeLine(108.0)?.originalText, '気長に取り組むことだね。');
});

test('Audio-First phonetic guardrail accepts Kanji/katakana fixes and rejects reversed-CN overwrites', () => {
  assert.equal(quickOfflineNormalize('せめてンターネットの使い方がわかればな'), 'せめてインターネットの使い方がわかればな');

  // Homophone Kanji fix -> 100% phonetic overlap -> ACCEPTED
  assert.ok(phoneticOverlapRatio('ふりーれんがまどうしょをよんでいる', 'ふりーれんがまどうしょをよんでいる') >= 0.35);

  // Reversed Chinese overwrite -> 0% phonetic overlap -> REJECTED
  assert.ok(phoneticOverlapRatio('きみといっしょなら', 'どんなこんなんものりこえられる') < 0.35);

  // Clean LLM output strips markdown/quotes/parenthetical furigana
  assert.equal(cleanLLMOutput('まほう', '「魔法(まほう)を使う」', false), '魔法を使う');

  // Stable single-line splitter preserves <= 26 chars untouched and splits cleanly on punctuation
  assert.equal(selectStableSingleLine('何年もかけていかなければいけないから、途中で挫折する魔法使いが大半だ。', 26), '途中で挫折する魔法使いが大半だ。');
});

test('VAD SpeechChunkSegmenter, WAV encoder, hallucination filter, and SRT round-trip work cleanly', async () => {
  const seg = new SpeechChunkSegmenter();
  const loud = new Float32Array(3200).fill(0.2);
  const quiet = new Float32Array(3200).fill(0.0);

  // Feed 1.0s of speech + 0.6s of silence -> should emit 1 clean timestamped chunk
  let emitted = null;
  for (let i = 0; i < 5; i++) emitted = seg.append(loud, 10.0 + i * 0.2) ?? emitted;
  for (let i = 0; i < 3; i++) emitted = seg.append(quiet, 11.0 + i * 0.2) ?? emitted;
  assert.ok(emitted, 'Expected VAD to emit speech chunk');
  assert.ok(emitted.startTime <= 10.05 && emitted.endTime > emitted.startTime);

  const wav = encodeWav16kMono(emitted.samples);
  assert.equal(wav.subarray(0, 4).toString('ascii'), 'RIFF');
  assert.equal(wav.subarray(8, 12).toString('ascii'), 'WAVE');
  assert.equal(cleanWhisperHallucinations('[音楽] ご視聴ありがとうございました。'), '');

  // SRT parse & export
  const mockFurigana = {
    async analyze(text) {
      return { segments: [{ surface: text, hiragana: null }], fullHiragana: text, fullRomaji: '' };
    }
  };
  const cues = await parseSRTOrVTT('1\n00:00:01,000 --> 00:00:03,500\nおはよう！\n', mockFurigana, false);
  assert.equal(cues.length, 1);
  assert.equal(cues[0].startSec, 1.0);
  assert.equal(cues[0].line.originalText, 'おはよう！');

  const srtOut = exportLinesToSRT([cues[0].line], false, false);
  assert.ok(srtOut.includes('00:00:00,000 -->') && srtOut.includes('おはよう！'));
});

test('SettingsStore migrates legacy v0 settings, clamps invalid values, and auto-recovers from corrupted JSON via .bak', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'anisub-settings-test-'));
  const plainCipher = {
    isAvailable: () => true,
    encrypt: (s) => 'plain:' + Buffer.from(s, 'utf8').toString('base64'),
    decrypt: (s) => (s.startsWith('plain:') ? Buffer.from(s.slice(6), 'base64').toString('utf8') : '')
  };

  try {
    // 1. Legacy v0 settings (no schemaVersion) + out-of-range delay -> migrates cleanly & preserves user preferences
    const settingsPath = path.join(tmpDir, SETTINGS_FILENAME);
    fs.writeFileSync(
      settingsPath,
      JSON.stringify({
        settings: {
          lookAheadDelaySeconds: 99,
          overlayFontSize: 30,
          overlayTheme: 'sakuraInk'
        },
        encryptedKeys: {
          gemini: plainCipher.encrypt('test-key-123')
        }
      }),
      'utf8'
    );

    const store1 = new SettingsStore(tmpDir, plainCipher);
    const s1 = store1.get();
    assert.equal(s1.lookAheadDelaySeconds, 8.0); // Clamped safely
    assert.equal(s1.overlayFontSize, 30);
    assert.equal(s1.overlayTheme, 'sakuraInk');
    assert.equal(s1.geminiAPIKey, 'test-key-123');

    const persisted = JSON.parse(fs.readFileSync(settingsPath, 'utf8'));
    assert.equal(persisted.schemaVersion, SETTINGS_SCHEMA_VERSION);

    // 2. Subsequent update creates rolling .bak backup
    store1.update({ overlayFontSize: 34 });
    const backupPath = path.join(tmpDir, SETTINGS_BACKUP_FILENAME);
    assert.ok(fs.existsSync(backupPath));

    // 3. Corrupt primary settings JSON -> store automatically recovers from .bak and retains .corrupt-* copy
    fs.writeFileSync(settingsPath, '{broken json!!!', 'utf8');
    const store2 = new SettingsStore(tmpDir, plainCipher);
    assert.equal(store2.get().overlayTheme, 'sakuraInk');
    assert.equal(store2.get().geminiAPIKey, 'test-key-123');
    assert.ok(store2.getRecoveryNotice()?.includes('備份還原'));
    const corruptFiles = fs.readdirSync(tmpDir).filter((f) => f.includes('.corrupt-'));
    assert.equal(corruptFiles.length, 1);

    // Pure migration guard rejects non-object payloads
    assert.throws(() => migrateSettingsPayload(['bad']));
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('App management enforces approved HTTPS release origins, SHA-256 verification, semver, and safe paths', async () => {
  assert.equal(compareSemver('1.0.0', '1.0.0'), 0);
  assert.equal(compareSemver('1.0.0', 'v1.1.0'), -1);
  assert.equal(compareSemver('1.2.0', '1.1.9'), 1);

  assert.equal(
    isApprovedReleaseDownloadURL('https://github.com/JasonWu314159/AniSub/releases/download/v1.1.0/AniSub-Setup-x64.exe'),
    true
  );
  assert.equal(
    isApprovedReleaseDownloadURL('https://github.com/JasonWu314159/AniSub/releases/download/v1.1.0/AniSub-Setup-x64.exe.sha256'),
    true
  );
  assert.equal(
    isApprovedReleaseDownloadURL('http://github.com/JasonWu314159/AniSub/releases/download/v1.1.0/AniSub-Setup-x64.exe'),
    false
  );
  assert.equal(
    isApprovedReleaseDownloadURL('https://evil.example.com/AniSub-Setup-x64.exe'),
    false
  );
  assert.equal(
    isApprovedReleaseDownloadURL('https://github.com/JasonWu314159/AniSub/releases/download/v1.1.0/other.exe'),
    false
  );
  assert.equal(isApprovedReleasesPageURL('https://github.com/JasonWu314159/AniSub/releases'), true);
  assert.equal(isApprovedReleasesPageURL('https://evil.example.com/releases'), false);

  const sampleHash = 'a'.repeat(64);
  assert.equal(parseSha256Text(`${sampleHash}  ${SETUP_FILENAME_X64}\n`), sampleHash);
  assert.equal(parseSha256Text(`${sampleHash}\n`), sampleHash);
  assert.equal(parseSha256Text(`${sampleHash}  other-file.exe`), null);
  assert.equal(extractAssetSha256({ name: SETUP_FILENAME_X64, digest: `sha256:${sampleHash.toUpperCase()}` }), sampleHash);
  assert.equal(extractAssetSha256({ name: SETUP_FILENAME_X64 }, `${sampleHash} *${SETUP_FILENAME_X64}`), sampleHash);

  assert.deepEqual(buildUninstallArgs(false), []);
  assert.deepEqual(buildUninstallArgs(true), [UNINSTALL_FULL_CLEAN_ARG]);

  assert.equal(isRunningFromTempOrDownloads('C:\\Users\\Jason\\Downloads\\AniSub\\AniSub.exe', true), true);
  assert.equal(isRunningFromTempOrDownloads('C:\\Users\\Jason\\AppData\\Local\\Temp\\AniSub.exe', true), true);
  assert.equal(isRunningFromTempOrDownloads('C:\\Users\\Jason\\AppData\\Local\\Programs\\AniSub\\AniSub.exe', true), false);
  assert.equal(isRunningFromTempOrDownloads('C:\\Users\\Jason\\Downloads\\dev\\electron.exe', false), false);

  const paths = resolveAppManagedPaths({
    execPath: 'C:\\Users\\Jason\\AppData\\Local\\Programs\\AniSub\\AniSub.exe',
    isPackaged: true,
    appDataDir: 'C:\\Users\\Jason\\AppData\\Roaming',
    localAppDataDir: 'C:\\Users\\Jason\\AppData\\Local',
    documentsDir: 'C:\\Users\\Jason\\Documents'
  });
  assert.ok(paths.roamingDataDir.endsWith('AniSub'));
  assert.ok(paths.localDataDir.endsWith('AniSub'));
  assert.notEqual(paths.userDocumentsDir, paths.roamingDataDir);

  // Verify real file SHA-256 helper
  const tmpFile = path.join(os.tmpdir(), `anisub-hash-test-${Date.now()}.txt`);
  try {
    fs.writeFileSync(tmpFile, 'AniSub', 'utf8');
    const digest = await computeFileSha256(tmpFile);
    assert.equal(digest.length, 64);
    assert.match(digest, /^[0-9a-f]{64}$/);
  } finally {
    fs.rmSync(tmpFile, { force: true });
  }
});

test('Windows packaging config, NSIS script, PowerShell scripts, and CI workflow stay aligned with AGENTS.md', () => {
  const winRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
  const pkg = JSON.parse(fs.readFileSync(path.join(winRoot, 'package.json'), 'utf8'));

  // Strictly ONE x64 NSIS Setup installer (<AppName>-Setup-x64.exe), no portable target
  assert.deepEqual(pkg.build.win.target, [{ target: 'nsis', arch: ['x64'] }]);
  assert.equal(pkg.build.win.artifactName, 'AniSub-Setup-${arch}.${ext}');
  assert.equal(pkg.scripts['dist:win-portable'], undefined);

  // Minimum-privilege per-user NSIS defaults + stable GUID + non-destructive default uninstall
  assert.equal(pkg.build.nsis.unicode, true);
  assert.equal(pkg.build.nsis.oneClick, false);
  assert.equal(pkg.build.nsis.perMachine, false);
  assert.equal(pkg.build.nsis.allowElevation, false);
  assert.equal(pkg.build.nsis.guid, APP_UNINSTALL_GUID);
  assert.equal(pkg.build.nsis.uninstallDisplayName, 'AniSub');
  assert.equal(pkg.build.nsis.createDesktopShortcut, true);
  assert.equal(pkg.build.nsis.createStartMenuShortcut, true);
  assert.equal(pkg.build.nsis.deleteAppDataOnUninstall, false);
  assert.equal(pkg.build.nsis.include, 'Scripts/installer.nsh');

  // UTF-8 BOM check on NSIS & PowerShell scripts containing Chinese text
  for (const rel of ['Scripts/installer.nsh', 'Scripts/install_whisper.ps1', 'Scripts/build_windows.ps1']) {
    const rawBuf = fs.readFileSync(path.join(winRoot, rel));
    assert.equal(rawBuf[0], 0xef, `${rel} must start with UTF-8 BOM`);
    assert.equal(rawBuf[1], 0xbb, `${rel} must start with UTF-8 BOM`);
    assert.equal(rawBuf[2], 0xbf, `${rel} must start with UTF-8 BOM`);
  }

  const nsh = fs.readFileSync(path.join(winRoot, 'Scripts/installer.nsh'), 'utf8');
  assert.ok(nsh.includes(APP_UNINSTALL_GUID));
  assert.ok(nsh.includes('${IfNot} ${isUpdated}'));
  assert.ok(nsh.includes('${StdUtils.TestParameter} $R9 "FULLCLEAN"'));
  assert.ok(nsh.includes('IfRebootFlag'));

  const ciPath = path.resolve(winRoot, '..', '.github', 'workflows', 'windows-build.yml');
  const ci = fs.readFileSync(ciPath, 'utf8');
  assert.ok(ci.includes('AniSub-Setup-x64.exe'));
  assert.ok(!ci.includes('gh release create'));
  assert.ok(!ci.includes('softprops/action-gh-release'));
});
