export function tokenizeForFts(text) {
  const tokens = new Set();
  for (const [word] of String(text ?? '').toLowerCase().matchAll(/[a-z0-9]{2,}|[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]+/gu)) {
    if (/^[a-z0-9]/.test(word)) tokens.add(word);
    else {
      const chars = [...word];
      if (chars.length === 1) tokens.add(chars[0]);
      for (let i = 1; i < chars.length && tokens.size < 400; i++) tokens.add(chars[i - 1] + chars[i]);
    }
    if (tokens.size >= 400) break;
  }
  return [...tokens];
}

export function buildFtsQuery(query) {
  return ftsQueryForTokens(tokenizeForFts(query));
}

export function ftsQueryForTokens(tokens) {
  return tokens.map(token => '"' + token + '"').join(' OR ');
}

export function normalizeVector(arr) {
  const norm = Math.sqrt(arr.reduce((sum, value) => sum + value * value, 0));
  return Float32Array.from(arr, value => norm ? value / norm : 0);
}

export function cosineSimilarity(a, b) {
  if (!a || !b || a.length !== b.length) return 0;
  let dot = 0, aa = 0, bb = 0;
  for (let i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    aa += a[i] * a[i];
    bb += b[i] * b[i];
  }
  return aa && bb ? Math.max(-1, Math.min(1, dot / Math.sqrt(aa * bb))) : 0;
}

export function vectorToBlob(vec) {
  return new Uint8Array(vec.buffer.slice(vec.byteOffset, vec.byteOffset + vec.byteLength));
}

export function blobToVector(blob) {
  return new Float32Array(Uint8Array.from(blob).buffer);
}

export function noteIndexText(note) {
  return [note.reading?.bookTitle, note.reading?.chapter, note.reading?.author, note.body].filter(Boolean).join('\n');
}

// Two independent 32-bit accumulators keep hashing fast during synchronous reconciliation.
export function contentHashHex(text) {
  let a = 2166136261, b = 0x9e3779b9;
  for (let i = 0; i < text.length; i++) {
    const ch = text.charCodeAt(i);
    a = Math.imul(a ^ ch, 16777619);
    b = Math.imul(b ^ ch, 0x85ebca6b);
    b ^= b >>> 13;
  }
  return [a, b].map(x => (x >>> 0).toString(16).padStart(8, '0')).join('');
}

export function extractNoteTags(body) {
  return [...new Set([...String(body ?? '').matchAll(/(?<![\p{L}\p{N}_])#([\p{L}\p{N}_]+(?:\/[\p{L}\p{N}_]+)*)/gu)]
    .map(([, tag]) => tag.toLowerCase()).filter(tag => /[^\p{N}]/u.test(tag)))];
}

export function noteMetadata(note) {
  return { tags: extractNoteTags(note.body), bookTitle: note.reading?.bookTitle?.trim().toLowerCase(), createdAt: note.createdAt };
}

function metaScore(a, b, sharedTags) {
  return Math.min(1, sharedTags.length * 0.35);
}

export function metaOverlapScore(a, b) {
  const left = noteMetadata(a), right = noteMetadata(b);
  return metaScore(left, right, left.tags.filter(tag => right.tags.includes(tag)));
}

export function fuseHybridScore({ cosine = 0, ftsNorm = 0, metaOverlap = 0, hasVectors, isQuery }) {
  const lexical = isQuery ? ftsNorm : 0.72 * ftsNorm + 0.28 * metaOverlap;
  return hasVectors ? 0.65 * Math.max(0, cosine) + 0.35 * lexical : lexical;
}

export function tokenOverlap(queryTokens, noteTokens, isQuery) {
  const matches = noteTokens.reduce((count, token) => count + Number(queryTokens.has(token)), 0);
  return matches / (isQuery ? queryTokens.size || 1 : Math.sqrt(queryTokens.size * noteTokens.length) || 1);
}

const SAME_FOCUS_BOOK_CAP = 1;
const OTHER_BOOK_CAP = 2;

export function diversifyRelated(ranked, metadata, focusId, limit) {
  const focusBook = metadata.get(focusId)?.bookTitle || null;
  const primary = [], sameBookLimited = [], otherOverflow = [], sameBookOverflow = [];
  const otherBookCounts = new Map();
  for (const item of ranked) {
    const bookKey = metadata.get(item.id)?.bookTitle || null;
    const isSameBook = Boolean(focusBook && bookKey && bookKey === focusBook);
    if (!bookKey) {
      primary.push(item);
    } else if (isSameBook) {
      (sameBookLimited.length < SAME_FOCUS_BOOK_CAP ? sameBookLimited : sameBookOverflow).push(item);
    } else {
      const count = otherBookCounts.get(bookKey) ?? 0;
      if (count < OTHER_BOOK_CAP) {
        otherBookCounts.set(bookKey, count + 1);
        primary.push(item);
      } else {
        otherOverflow.push(item);
      }
    }
  }
  return [...primary, ...sameBookLimited, ...otherOverflow, ...sameBookOverflow].slice(0, limit);
}

export function hydrateWalkFeedback(rules, metadata, allTokens, vectors) {
  return rules && {
    ...rules,
    negativeNotes: [...(rules.excludedNoteIds ?? [])].filter(id => metadata.has(id)).map(id => ({
      id, tags: metadata.get(id).tags, tokens: allTokens.get(id), vector: vectors?.get(id)?.vector,
    })),
  };
}

export function rankNoteIds(metadata, { focusId, queryTokens, limit = 10, excludeIds = [], includeIds, vector, vectors, matches, allTokens, walkFeedback }) {
  const isQuery = focusId === undefined;
  const focus = metadata.get(focusId);
  const excluded = new Set(excludeIds);
  const included = includeIds == null || includeIds instanceof Set ? includeIds : new Set(includeIds);
  if (!isQuery) excluded.add(focusId);
  const tokens = new Set(queryTokens);
  if (isQuery && !tokens.size) return [];
  const ranked = [];
  for (const id of walkFeedback?.excludedNoteIds ?? []) excluded.add(id);
  const blockedBooks = new Set(walkFeedback?.excludedBooks);
  const blockedTags = walkFeedback?.excludedTags ?? [];
  for (const [id, note] of metadata) {
    if (excluded.has(id) || (included && !included.has(id))) continue;
    if (blockedBooks.has(note.bookTitle) || blockedTags.some(blocked => note.tags.some(tag => tag === blocked || tag.startsWith(blocked + '/')))) continue;
    const candidateVector = vectors?.get(id)?.vector;
    const hasVectors = Boolean(vector && candidateVector && vector.length === candidateVector.length);
    const noteTokens = matches.get(id);
    const sharedTags = focus?.tags.length && note.tags.length ? focus.tags.filter(tag => note.tags.includes(tag)) : [];
    const score = fuseHybridScore({
      cosine: hasVectors ? cosineSimilarity(vector, candidateVector) : 0,
      ftsNorm: noteTokens ? tokenOverlap(tokens, noteTokens, isQuery) : 0,
      metaOverlap: focus ? metaScore(focus, note, sharedTags) : 0,
      hasVectors, isQuery,
    });
    if (score > 0) ranked.push({ id, score, relevancePercent: Math.round(score * 100), sharedTags });
  }
  const compare = (a, b) => b.score - a.score || String(metadata.get(b.id).createdAt).localeCompare(String(metadata.get(a.id).createdAt)) || a.id.localeCompare(b.id);
  ranked.sort(compare);
  if (walkFeedback?.negativeNotes?.length) {
    ranked.length = Math.min(ranked.length, Math.max(limit * 10, 100));
    const negatives = walkFeedback.negativeNotes.map(n => ({ ...n, tokens: new Set(n.tokens), tags: n.tags ?? [] }));
    for (const candidate of ranked) {
      const cVector = vectors?.get(candidate.id)?.vector;
      const cTokens = allTokens?.get(candidate.id) ?? matches.get(candidate.id) ?? [];
      const note = metadata.get(candidate.id);
      let maxExcess = 0;
      for (const n of negatives) {
        const excess = cVector?.length && cVector.length === n.vector?.length
          ? (cosineSimilarity(cVector, n.vector) - 0.62) / 0.38
          : (0.72 * tokenOverlap(n.tokens, cTokens, false) + 0.28 * metaScore(n, note, n.tags.filter(tag => note.tags.includes(tag))) - 0.25) / 0.75;
        maxExcess = Math.max(maxExcess, Math.min(1, excess));
        if (maxExcess === 1) break;
      }
      candidate.score *= 1 - 0.85 * maxExcess;
      candidate.relevancePercent = Math.round(candidate.score * 100);
    }
    ranked.sort(compare);
  }
  return isQuery ? ranked.slice(0, limit) : diversifyRelated(ranked, metadata, focusId, limit);
}

function rankLexicalNotes(notes, queryTokens, opts, focus) {
  const byId = new Map(), metadata = new Map(), matches = new Map();
  for (const note of notes) {
    byId.set(note.id, note);
    metadata.set(note.id, noteMetadata(note));
    matches.set(note.id, tokenizeForFts(noteIndexText(note)));
  }
  if (focus) metadata.set(focus.id, noteMetadata(focus));
  const walkFeedback = opts.walkFeedback && hydrateWalkFeedback(opts.walkFeedback, metadata, matches);
  return rankNoteIds(metadata, { ...opts, queryTokens, matches, walkFeedback, focusId: focus?.id })
    .map(item => ({ ...item, note: byId.get(item.id) }));
}

export function lexicalFallbackRelated(focusNote, allNotes, limit, { walkFeedback } = {}) {
  return rankLexicalNotes(allNotes, tokenizeForFts(noteIndexText(focusNote)), { limit, walkFeedback }, focusNote);
}

export function lexicalFallbackSearch(query, allNotes, opts) {
  const tokens = tokenizeForFts(query);
  return tokens.length ? rankLexicalNotes(allNotes, tokens, opts) : [];
}

export function escapeContextTags(text) {
  return text.replace(/<(\/?(?:当前笔记|长期个人画像|用户引用笔记|相关历史笔记|画像生成任务|洞察笔记资料|洞察视角任务|写作风格资料|写作风格提炼任务))>/g, '‹$1›');
}

export function buildNoteContextBlock(entries, { maxTotalChars = 12000, pinBudget = maxTotalChars, pinnedMaxChars = 2000, retrievedMaxChars = 1000, citationMaxChars = 2000, startIndex = 1, maxItems = 20, seen = null } = {}) {
  if (maxItems <= 0 || maxTotalChars <= 0) return { text: '', citations: [] };
  const lines = [];
  const citations = [];
  seen ??= new Set();
  let remaining = maxTotalChars;
  let remainingPinned = entries.filter(entry => entry.pinned).length;
  for (const entry of entries) {
    let cap = remaining;
    if (entry.pinned) {
      cap = Math.min(remaining, Math.floor((pinBudget - 2 * (remainingPinned - 1)) / remainingPinned));
      remainingPinned--;
    }
    const note = entry.note ?? entry;
    const { id, body, createdAt, reading } = note;
    if (!body?.trim() || (id && seen.has(id))) continue;
    const ref = 'N' + (startIndex + lines.length);
    const date = createdAt?.slice(0, 10) ?? '';
    const bookTitle = reading?.bookTitle;
    const label = '[' + ref + '] (' + (date ? date + ' | ' : '');
    const title = escapeContextTags(bookTitle || '日志').replace(/\s+/g, ' ');
    const titleCap = entry.pinned ? Math.min(Math.max(40, cap - 80), Math.max(0, cap - label.length - 3)) : title.length;
    const prefix = label + title.slice(0, titleCap) + ') ';
    const excerpt = body.trim().replace(/\r?\n(?=\[N\d+\])/g, '\n ')
      .slice(0, Math.min(entry.pinned ? pinnedMaxChars : retrievedMaxChars, Math.max(0, cap - prefix.length)));
    if (!excerpt.trim()) {
      if (entry.pinned) continue;
      break;
    }
    lines.push(prefix + escapeContextTags(excerpt));
    const used = prefix.length + excerpt.length + 2;
    remaining -= used;
    if (entry.pinned) pinBudget -= used;
    if (id) {
      seen.add(id);
      citations.push({ ref, noteId: id, createdAt, excerpt: excerpt.slice(0, citationMaxChars), ...(bookTitle ? { bookTitle } : {}) });
    }
    if (lines.length >= maxItems) break;
  }
  return { text: lines.join('\n\n'), citations };
}

export function extractCitedRefs(replyText, citations) {
  const refs = new Set([...replyText.matchAll(/\[(N\d+)\]/g)].map(([, ref]) => ref));
  return { citations: citations.filter(citation => refs.has(citation.ref)), allCitations: citations };
}

export function packNoteContext({ currentNote = '', profileText = '', pinnedNotes = [], retrievedNotes = [], maxChars = 12000 }) {
  profileText = profileText.trim();
  const [focus, profile, pins, recall] = ['当前笔记', '长期个人画像', '用户引用笔记', '相关历史笔记'];
  const wrap = (tag, body) => `<${tag}>\n${body}\n</${tag}>`;
  const overhead = tag => wrap(tag, '').length + 2;
  const blocks = new Map();
  const citations = [];
  const seen = new Set();
  let remaining = maxChars;
  let usedItems = 0;
  const bodyBudget = tag => Math.max(0, remaining - overhead(tag) + (blocks.size ? 0 : 2));
  const add = (tag, body) => {
    if (!body) return;
    const block = wrap(tag, body);
    remaining -= block.length + (blocks.size ? 2 : 0);
    blocks.set(tag, block);
  };
  const addNotes = (tag, entries, options) => {
    const result = buildNoteContextBlock(entries.filter(entry => (entry.note ?? entry).id), {
      seen, startIndex: usedItems + 1, maxItems: 20 - usedItems, maxTotalChars: bodyBudget(tag), ...options,
    });
    if (result.text) {
      add(tag, result.text);
      usedItems += result.citations.length;
      citations.push(...result.citations);
    }
  };

  if (typeof currentNote === 'string') {
    const available = bodyBudget(focus);
    const hasOtherBlocks = profileText || pinnedNotes.length || retrievedNotes.length;
    const cap = hasOtherBlocks ? Math.min(6000, Math.floor(available * 0.5)) : available;
    add(focus, escapeContextTags(currentNote.trim().slice(0, cap)));
  } else if (currentNote) {
    addNotes(focus, [{ note: currentNote, pinned: true }], { maxItems: 1, pinnedMaxChars: 6000 });
  }

  const recallOverhead = retrievedNotes.length ? overhead(recall) : 0;
  const available = Math.max(0, bodyBudget(pins) - recallOverhead - (profileText ? overhead(profile) : 0));
  const recallReserve = retrievedNotes.length ? Math.min(2400, Math.floor(available * 0.25)) : 0;
  const profileReserve = Math.min(profileText.length, 2400);
  const pinBudget = Math.max(0, available - recallReserve - profileReserve);
  addNotes(pins, pinnedNotes.map(note => ({ note, pinned: true })), { maxTotalChars: pinBudget, pinBudget });
  add(profile, escapeContextTags(profileText.slice(0, Math.max(0, bodyBudget(profile) - recallReserve - recallOverhead))));
  addNotes(recall, retrievedNotes);
  return { text: [focus, profile, pins, recall].map(tag => blocks.get(tag)).filter(Boolean).join('\n\n'), citations };
}

export function packRelayNoteContext(options) {
  return packNoteContext(options).text;
}
