import {t} from './i18n.mjs';

export function formatTime(value) {
  const seconds = Math.max(0, Math.floor(Number(value) || 0));
  return seconds >= 3600 ? `${Math.floor(seconds / 3600)}:${String(Math.floor(seconds / 60) % 60).padStart(2, '0')}:${String(seconds % 60).padStart(2, '0')}` : `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}
export function segmentAt(segments, time) {
  return segments.findIndex(s => time >= s.start && time < s.end);
}

// The first prefix ending after the playhead contains the earliest possible match,
// even when a long turn spans several shorter ones.
export function indexSegments(segments) {
  const latestEnd = new Float64Array(segments.length);
  let previousStart = -Infinity;
  for (let i = 0; i < segments.length; i++) {
    const {start, end} = segments[i];
    if (!Number.isFinite(start) || !Number.isFinite(end) || start < previousStart) {
      return time => segmentAt(segments, time);
    }
    previousStart = start;
    latestEnd[i] = i ? Math.max(latestEnd[i - 1], end) : end;
  }
  return time => {
    let low = 0, high = latestEnd.length;
    while (low < high) {
      const mid = Math.floor((low + high) / 2);
      if (latestEnd[mid] > time) high = mid;
      else low = mid + 1;
    }
    return low < segments.length && segments[low].start <= time ? low : -1;
  };
}

// Keep one location per turn even when a common word occurs hundreds of times.
export function findTurns(segments, query) {
  const literal = query.trim();
  if (!literal) return [];
  const pattern = new RegExp(literal.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'iu');
  const matches = [];
  for (const [index, segment] of segments.entries()) {
    const match = pattern.exec(segment.text);
    if (match) matches.push({index, start: match.index, end: match.index + match[0].length});
  }
  return matches;
}
export function speakerBadge(segment) {
  const number = /^SPEAKER_\d{1,4}$/.test(segment.speaker) ? Number(segment.speaker.slice(8)) : null;
  const label = segment.is_user ? t('You') : segment.speaker_name || (number === null ? '' : t('Speaker {number}', {number: number + 1}));
  return {label, tone: number === null ? 'neutral' : String(number % 4)};
}
export function seekTo(audio, time, duration) {
  audio.currentTime = Math.max(0, Math.min(time, duration));
}
export async function playFrom(audio, time, duration) {
  seekTo(audio, time, duration);
  await audio.play();
}
