import fs from 'node:fs';
import vm from 'node:vm';

const file = 'public/ed_master.html';
const html = fs.readFileSync(file, 'utf8');
const required = [
  'window.downloadYouTubeVideoOffline',
  'window.confirmNativeOfflineDownload',
  'getActiveDownloads',
  'pauseDownload',
  'resumeDownload',
  'cancelDownload',
  'ed-native-download-card',
  'edv-wrap .plyr__controls'
];
for (const marker of required) {
  if (!html.includes(marker)) {
    throw new Error('Missing native download/player integration marker: ' + marker);
  }
}

const pattern = /<script\\b([^>]*)>([\\s\\S]*?)<\\/script\\s*>/gi;
let checked = 0;
let skipped = 0;
let match;
while ((match = pattern.exec(html)) !== null) {
  const attributes = match[1] || '';
  const source = match[2] || '';
  if (/\\bsrc\\s*=/i.test(attributes) || /\\btype\\s*=\\s*["']module["']/i.test(attributes)) {
    skipped++;
    continue;
  }
  if (!source.trim()) continue;
  checked++;
  try {
    new vm.Script(source, { filename: file + ':inline-script-' + checked });
  } catch (error) {
    throw new Error('Inline JavaScript syntax error in block ' + checked + ': ' + error.message);
  }
}
if (checked === 0) throw new Error('No inline JavaScript blocks were checked.');
console.log('Validated ' + checked + ' inline JavaScript blocks in ' + file + '; skipped ' + skipped + ' external/module blocks.');
