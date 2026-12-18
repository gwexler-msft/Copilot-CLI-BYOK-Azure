'use strict';

const fs = require('node:fs');
const path = require('node:path');

const SCHEMA_VERSION = 1;
const HEAT_HOURS = Object.freeze(Array.from({ length: 13 }, (_, index) => index + 7));
const DAY_NAMES = Object.freeze(['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday']);
const MAX_INPUT_BYTES = 100 * 1024 * 1024;
const CONTROL_CHARACTERS = /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/u;
const BIDI_CONTROL_CHARACTERS = /[\u202a-\u202e\u2066-\u2069]/u;

function fail(location, message) {
  throw new Error(`${location}: ${message}`);
}

function isPlainObject(value) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  const prototype = Object.getPrototypeOf(value);
  return prototype === Object.prototype || prototype === null;
}

function requireObject(value, location) {
  if (!isPlainObject(value)) fail(location, 'must be an object');
  return value;
}

function requireArray(value, location, { allowEmpty = false } = {}) {
  if (!Array.isArray(value)) fail(location, 'must be an array');
  if (!allowEmpty && value.length === 0) fail(location, 'must not be empty');
  return value;
}

function requireString(value, location, { maxLength = 4096, allowNewlines = false } = {}) {
  if (typeof value !== 'string' || value.length === 0 || value.trim() !== value) {
    fail(location, 'must be a non-empty string without surrounding whitespace');
  }
  if (value.length > maxLength) fail(location, `must not exceed ${maxLength} characters`);
  if (CONTROL_CHARACTERS.test(value) || BIDI_CONTROL_CHARACTERS.test(value)) {
    fail(location, 'contains unsafe control characters');
  }
  if (!allowNewlines && /[\r\n]/u.test(value)) fail(location, 'must be a single line');
  return value;
}

function requireFiniteNumber(value, location, { minimum = -Number.MAX_SAFE_INTEGER, positive = false } = {}) {
  if (typeof value !== 'number' || !Number.isFinite(value) || Math.abs(value) > Number.MAX_SAFE_INTEGER) {
    fail(location, 'must be a finite JSON number within the safe numeric range');
  }
  if (positive ? value <= 0 : value < minimum) {
    fail(location, positive ? 'must be greater than zero' : `must be at least ${minimum}`);
  }
  return value;
}

function requireNullableNonnegativeNumber(value, location) {
  if (value === null) return null;
  return requireFiniteNumber(value, location, { minimum: 0 });
}

function requireNonnegativeInteger(value, location) {
  if (!Number.isSafeInteger(value) || value < 0) fail(location, 'must be a nonnegative safe integer');
  return value;
}

function parseCalendarDate(value, location, compact = false) {
  const pattern = compact ? /^(\d{4})(\d{2})(\d{2})$/u : /^(\d{4})-(\d{2})-(\d{2})$/u;
  const match = pattern.exec(String(value));
  if (!match) fail(location, compact ? 'must use yyyymmdd format' : 'must use yyyy-MM-dd format');
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const date = new Date(0);
  date.setUTCFullYear(year, month - 1, day);
  date.setUTCHours(0, 0, 0, 0);
  if (date.getUTCFullYear() !== year || date.getUTCMonth() !== month - 1 || date.getUTCDate() !== day) {
    fail(location, 'is not a valid calendar date');
  }
  return {
    year,
    month,
    day,
    epochMs: date.getTime(),
    key: `${match[1]}-${match[2]}-${match[3]}`,
    compactKey: `${match[1]}${match[2]}${match[3]}`
  };
}

function parseUtcInstant(value, location) {
  requireString(value, location, { maxLength: 64 });
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/u.exec(value);
  if (!match) fail(location, 'must be an ISO 8601 timestamp with an explicit UTC offset');
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = Number(match[6]);
  const millisecond = Number((match[7] || '').padEnd(3, '0').slice(0, 3));
  if (hour > 23 || minute > 59 || second > 59) fail(location, 'contains an invalid time');
  const localDate = parseCalendarDate(`${match[1]}-${match[2]}-${match[3]}`, location);
  let offsetMinutes = 0;
  if (match[8] !== 'Z') {
    const offsetHour = Number(match[8].slice(1, 3));
    const offsetMinute = Number(match[8].slice(4, 6));
    if (offsetHour > 14 || offsetMinute > 59 || (offsetHour === 14 && offsetMinute !== 0)) {
      fail(location, 'contains an invalid UTC offset');
    }
    offsetMinutes = (offsetHour * 60 + offsetMinute) * (match[8][0] === '+' ? 1 : -1);
  }
  const localEpochMs = localDate.epochMs + hour * 3600000 + minute * 60000 + second * 1000 + millisecond;
  const epochMs = localEpochMs - offsetMinutes * 60000;
  if (!Number.isFinite(epochMs)) fail(location, 'is outside the supported date range');
  return new Date(epochMs);
}

function dayKeyFromUtcValue(value, location) {
  if (typeof value !== 'string') fail(location, 'must be a string');
  if (/^\d{4}-\d{2}-\d{2}$/u.test(value)) return parseCalendarDate(value, location).key;
  const instant = parseUtcInstant(value, location);
  if (instant.getUTCHours() !== 0 || instant.getUTCMinutes() !== 0 || instant.getUTCSeconds() !== 0 || instant.getUTCMilliseconds() !== 0) {
    fail(location, 'must identify a UTC day at 00:00:00');
  }
  return instant.toISOString().slice(0, 10);
}

function usageDateKey(value, location) {
  if (typeof value === 'number') {
    if (!Number.isSafeInteger(value)) fail(location, 'must be a yyyymmdd string or integer');
    value = String(value);
  }
  if (typeof value !== 'string') fail(location, 'must be a yyyymmdd string or integer');
  return parseCalendarDate(value, location, true).key;
}

function validateMetadataTree(value, location, state = { nodes: 0 }, depth = 0) {
  state.nodes += 1;
  if (state.nodes > 2000) fail(location, 'contains too many metadata values');
  if (depth > 10) fail(location, 'is nested too deeply');
  if (value === null || typeof value === 'boolean') return;
  if (typeof value === 'number') {
    requireFiniteNumber(value, location);
    return;
  }
  if (typeof value === 'string') {
    requireString(value, location, { maxLength: 16384, allowNewlines: true });
    return;
  }
  if (Array.isArray(value)) {
    if (value.length > 1000) fail(location, 'contains too many array entries');
    value.forEach((entry, index) => validateMetadataTree(entry, `${location}[${index}]`, state, depth + 1));
    return;
  }
  requireObject(value, location);
  const entries = Object.entries(value);
  if (entries.length > 1000) fail(location, 'contains too many object properties');
  for (const [key, entry] of entries) {
    requireString(key, `${location} property name`, { maxLength: 256 });
    validateMetadataTree(entry, `${location}.${key}`, state, depth + 1);
  }
}

function sumNumbers(values) {
  let sum = 0;
  let compensation = 0;
  for (const value of values) {
    const adjusted = value - compensation;
    const next = sum + adjusted;
    compensation = (next - sum) - adjusted;
    sum = next;
  }
  if (!Number.isFinite(sum) || Math.abs(sum) > Number.MAX_SAFE_INTEGER) {
    throw new Error('A numeric aggregate exceeded the safe numeric range.');
  }
  return Object.is(sum, -0) ? 0 : sum;
}

function sumNullableField(rows, field) {
  const values = rows.map(row => row[field]).filter(value => value !== null);
  return values.length ? sumNumbers(values) : null;
}

function sumFieldOrZero(rows, field) {
  return sumNumbers(rows.map(row => row[field]).filter(value => value !== null));
}

function sumSafeIntegers(values, location = 'integer aggregate') {
  let total = 0;
  for (const value of values) {
    total += value;
    if (!Number.isSafeInteger(total)) fail(location, 'exceeds the safe integer range');
  }
  return total;
}

function reconciliationTolerance(left, right, rowCount = 1) {
  return Math.max(0.01, Math.max(Math.abs(left), Math.abs(right)) * 0.000001, rowCount * 0.0000006);
}

function assertMoneyClose(location, left, right, rowCount = 1) {
  const difference = Math.abs(left - right);
  const tolerance = reconciliationTolerance(left, right, rowCount);
  if (difference > tolerance) {
    fail(location, `does not reconcile (${left} versus ${right}; tolerance ${tolerance})`);
  }
}

function assertTokenEqual(location, left, right) {
  if (left !== right) fail(location, `does not reconcile (${left} versus ${right})`);
}

function validateBundle(bundle) {
  requireObject(bundle, 'bundle');
  if (bundle.schemaVersion !== SCHEMA_VERSION) fail('bundle.schemaVersion', `must equal ${SCHEMA_VERSION}`);

  const metadata = requireObject(bundle.metadata, 'bundle.metadata');
  requireString(metadata.reportTitle, 'bundle.metadata.reportTitle', { maxLength: 300 });
  requireString(metadata.classificationNotice, 'bundle.metadata.classificationNotice', { maxLength: 2000, allowNewlines: true });
  requireString(metadata.reportingMonth, 'bundle.metadata.reportingMonth', { maxLength: 7 });
  if (!/^\d{4}-(?:0[1-9]|1[0-2])$/u.test(metadata.reportingMonth)) {
    fail('bundle.metadata.reportingMonth', 'must use yyyy-MM format');
  }
  const fromUtc = parseUtcInstant(metadata.fromUtc, 'bundle.metadata.fromUtc');
  const untilUtc = parseUtcInstant(metadata.untilUtcExclusive, 'bundle.metadata.untilUtcExclusive');
  const generatedAtUtc = parseUtcInstant(metadata.generatedAtUtc, 'bundle.metadata.generatedAtUtc');
  const [reportYear, reportMonth] = metadata.reportingMonth.split('-').map(Number);
  const monthStart = new Date(0);
  monthStart.setUTCFullYear(reportYear, reportMonth - 1, 1);
  monthStart.setUTCHours(0, 0, 0, 0);
  const nextMonth = new Date(monthStart.getTime());
  nextMonth.setUTCMonth(nextMonth.getUTCMonth() + 1);
  if (fromUtc.getTime() !== monthStart.getTime()) {
    fail('bundle.metadata.fromUtc', 'must be the first instant of reportingMonth in UTC');
  }
  if (untilUtc <= fromUtc || untilUtc > nextMonth) {
    fail('bundle.metadata.untilUtcExclusive', 'must be after fromUtc and no later than the next UTC month boundary');
  }
  if (generatedAtUtc < untilUtc) fail('bundle.metadata.generatedAtUtc', 'must not precede the exclusive data cutoff');
  requireString(metadata.localTimeZone, 'bundle.metadata.localTimeZone', { maxLength: 128 });
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: metadata.localTimeZone }).format(new Date(0));
  } catch {
    fail('bundle.metadata.localTimeZone', 'must be a supported IANA time-zone identifier');
  }
  const monthlyTarget = requireFiniteNumber(metadata.monthlyTargetPerCaller, 'bundle.metadata.monthlyTargetPerCaller', { positive: true });
  const rateSnapshot = requireObject(metadata.rateSnapshot, 'bundle.metadata.rateSnapshot');
  if (Object.keys(rateSnapshot).length === 0) fail('bundle.metadata.rateSnapshot', 'must contain reviewed-rate metadata');
  validateMetadataTree(rateSnapshot, 'bundle.metadata.rateSnapshot');
  if (!Array.isArray(metadata.sources) && !isPlainObject(metadata.sources)) {
    fail('bundle.metadata.sources', 'must be a non-empty array or object');
  }
  if (Object.keys(metadata.sources).length === 0) fail('bundle.metadata.sources', 'must not be empty');
  validateMetadataTree(metadata.sources, 'bundle.metadata.sources');

  const callerRows = requireArray(bundle.callerAttribution, 'bundle.callerAttribution');
  const callerKeys = new Set();
  const callerIdentityMetadata = new Map();
  callerRows.forEach((row, index) => {
    const location = `bundle.callerAttribution[${index}]`;
    requireObject(row, location);
    const tier = requireString(row.Tier, `${location}.Tier`, { maxLength: 512 });
    const surface = requireString(row.Surface, `${location}.Surface`, { maxLength: 512 });
    const callerName = requireString(row.CallerName, `${location}.CallerName`, { maxLength: 2048 });
    const callerId = requireString(row.CallerId, `${location}.CallerId`, { maxLength: 2048 });
    const models = requireArray(row.Models, `${location}.Models`);
    const modelNames = new Set();
    models.forEach((model, modelIndex) => {
      const name = requireString(model, `${location}.Models[${modelIndex}]`, { maxLength: 512 });
      if (modelNames.has(name)) fail(`${location}.Models`, `contains duplicate model ${name}`);
      modelNames.add(name);
    });
    requireNonnegativeInteger(row.TotalTokens, `${location}.TotalTokens`);
    requireNullableNonnegativeNumber(row.ReferenceEquivalentUsd, `${location}.ReferenceEquivalentUsd`);
    requireNullableNonnegativeNumber(row.AllocatedActualUsd, `${location}.AllocatedActualUsd`);
    requireString(row.Coverage, `${location}.Coverage`, { maxLength: 1024 });
    const target = requireFiniteNumber(row.MonthlyUsdTarget, `${location}.MonthlyUsdTarget`, { positive: true });
    assertMoneyClose(`${location}.MonthlyUsdTarget`, target, monthlyTarget, 1);
    const compositeKey = `${tier}\u0000${surface}\u0000${callerId}`;
    if (callerKeys.has(compositeKey)) fail(location, 'duplicates a Tier/Surface/CallerId row');
    callerKeys.add(compositeKey);
    const previous = callerIdentityMetadata.get(callerId);
    if (previous && (previous.callerName !== callerName || Math.abs(previous.target - target) > 1e-9)) {
      fail(location, 'conflicts with another row for the same stable CallerId');
    }
    callerIdentityMetadata.set(callerId, { callerName, target });
  });

  const groupRows = requireArray(bundle.groupModelAttribution, 'bundle.groupModelAttribution');
  const groupKeys = new Set();
  groupRows.forEach((row, index) => {
    const location = `bundle.groupModelAttribution[${index}]`;
    requireObject(row, location);
    const tier = requireString(row.Tier, `${location}.Tier`, { maxLength: 512 });
    const model = requireString(row.Model, `${location}.Model`, { maxLength: 512 });
    requireNonnegativeInteger(row.TotalTokens, `${location}.TotalTokens`);
    requireNullableNonnegativeNumber(row.ReferenceEquivalentUsd, `${location}.ReferenceEquivalentUsd`);
    requireNullableNonnegativeNumber(row.AllocatedActualUsd, `${location}.AllocatedActualUsd`);
    requireString(row.Coverage, `${location}.Coverage`, { maxLength: 1024 });
    const key = `${tier}\u0000${model}`;
    if (groupKeys.has(key)) fail(location, 'duplicates a Tier/Model row');
    groupKeys.add(key);
  });

  const dailyRows = requireArray(bundle.dailyModelAttribution, 'bundle.dailyModelAttribution');
  const dailyKeys = new Set();
  dailyRows.forEach((row, index) => {
    const location = `bundle.dailyModelAttribution[${index}]`;
    requireObject(row, location);
    const dayKey = dayKeyFromUtcValue(row.DayUtc, `${location}.DayUtc`);
    const day = parseCalendarDate(dayKey, `${location}.DayUtc`);
    if (day.epochMs < monthStart.getTime() || day.epochMs >= nextMonth.getTime() || day.epochMs >= untilUtc.getTime()) {
      fail(`${location}.DayUtc`, 'falls outside the observed UTC reporting interval');
    }
    const model = requireString(row.Model, `${location}.Model`, { maxLength: 512 });
    requireNonnegativeInteger(row.TotalTokens, `${location}.TotalTokens`);
    requireNullableNonnegativeNumber(row.ReferenceEquivalentUsd, `${location}.ReferenceEquivalentUsd`);
    requireNullableNonnegativeNumber(row.AttributedActualUsd, `${location}.AttributedActualUsd`);
    requireString(row.Coverage, `${location}.Coverage`, { maxLength: 1024 });
    const key = `${dayKey}\u0000${model}`;
    if (dailyKeys.has(key)) fail(location, 'duplicates a DayUtc/Model row');
    dailyKeys.add(key);
  });

  const hourlyRows = requireArray(bundle.hourlyDemand, 'bundle.hourlyDemand');
  const hourlyKeys = new Set();
  const localLowerBound = fromUtc.getTime() - 2 * 86400000;
  const localUpperBound = untilUtc.getTime() + 2 * 86400000;
  hourlyRows.forEach((row, index) => {
    const location = `bundle.hourlyDemand[${index}]`;
    requireObject(row, location);
    const localDate = parseCalendarDate(row.LocalDate, `${location}.LocalDate`);
    if (localDate.epochMs < localLowerBound || localDate.epochMs > localUpperBound) {
      fail(`${location}.LocalDate`, 'is not plausibly within the reporting interval');
    }
    const dayOfWeek = requireNonnegativeInteger(row.LocalDayOfWeek, `${location}.LocalDayOfWeek`);
    if (dayOfWeek > 6 || dayOfWeek !== new Date(localDate.epochMs).getUTCDay()) {
      fail(`${location}.LocalDayOfWeek`, 'must match LocalDate using Sunday=0');
    }
    const hour = requireNonnegativeInteger(row.LocalHour, `${location}.LocalHour`);
    if (hour > 23) fail(`${location}.LocalHour`, 'must be between 0 and 23');
    requireNonnegativeInteger(row.TotalTokens, `${location}.TotalTokens`);
    const invalidValues = requireNonnegativeInteger(row.InvalidValues, `${location}.InvalidValues`);
    if (invalidValues !== 0) fail(`${location}.InvalidValues`, 'must be zero for an executive report');
    const key = `${localDate.key}\u0000${hour}`;
    if (hourlyKeys.has(key)) fail(location, 'duplicates a LocalDate/LocalHour row');
    hourlyKeys.add(key);
  });

  const detailedCosts = requireArray(bundle.costDetailed, 'bundle.costDetailed');
  detailedCosts.forEach((row, index) => {
    const location = `bundle.costDetailed[${index}]`;
    requireObject(row, location);
    if (!Object.prototype.hasOwnProperty.call(row, 'PreTaxCost')) fail(location, 'must contain PreTaxCost');
    requireFiniteNumber(row.PreTaxCost, `${location}.PreTaxCost`);
  });

  const dailyCosts = requireArray(bundle.costDaily, 'bundle.costDaily');
  const costDays = new Set();
  dailyCosts.forEach((row, index) => {
    const location = `bundle.costDaily[${index}]`;
    requireObject(row, location);
    if (!Object.prototype.hasOwnProperty.call(row, 'PreTaxCost')) fail(location, 'must contain PreTaxCost');
    requireFiniteNumber(row.PreTaxCost, `${location}.PreTaxCost`);
    const dayKey = usageDateKey(row.UsageDate, `${location}.UsageDate`);
    const day = parseCalendarDate(dayKey, `${location}.UsageDate`);
    if (day.epochMs < monthStart.getTime() || day.epochMs >= nextMonth.getTime() || day.epochMs >= untilUtc.getTime()) {
      fail(`${location}.UsageDate`, 'falls outside the observed UTC reporting interval');
    }
    if (costDays.has(dayKey)) fail(location, 'duplicates a UsageDate row');
    costDays.add(dayKey);
  });

  const callerTokens = sumSafeIntegers(callerRows.map(row => row.TotalTokens), 'caller token total');
  const groupTokens = sumSafeIntegers(groupRows.map(row => row.TotalTokens), 'group/model token total');
  const dailyTokens = sumSafeIntegers(dailyRows.map(row => row.TotalTokens), 'daily/model token total');
  const hourlyTokens = sumSafeIntegers(hourlyRows.map(row => row.TotalTokens), 'hourly token total');
  assertTokenEqual('caller and group/model token totals', callerTokens, groupTokens);
  assertTokenEqual('caller and daily/model token totals', callerTokens, dailyTokens);
  assertTokenEqual('daily/model and hourly token totals', dailyTokens, hourlyTokens);

  const callerReference = sumFieldOrZero(callerRows, 'ReferenceEquivalentUsd');
  const groupReference = sumFieldOrZero(groupRows, 'ReferenceEquivalentUsd');
  const dailyReference = sumFieldOrZero(dailyRows, 'ReferenceEquivalentUsd');
  const callerAttributed = sumFieldOrZero(callerRows, 'AllocatedActualUsd');
  const groupAttributed = sumFieldOrZero(groupRows, 'AllocatedActualUsd');
  const dailyAttributed = sumFieldOrZero(dailyRows, 'AttributedActualUsd');
  const attributionRowCount = callerRows.length + groupRows.length + dailyRows.length;
  assertMoneyClose('caller and group/model reference diagnostic totals', callerReference, groupReference, attributionRowCount);
  assertMoneyClose('caller and daily/model reference diagnostic totals', callerReference, dailyReference, attributionRowCount);
  assertMoneyClose('caller and group/model attributed actual totals', callerAttributed, groupAttributed, attributionRowCount);
  assertMoneyClose('caller and daily/model attributed actual totals', callerAttributed, dailyAttributed, attributionRowCount);

  const callerByTier = aggregateByKey(callerRows, row => row.Tier, 'AllocatedActualUsd');
  const groupByTier = aggregateByKey(groupRows, row => row.Tier, 'AllocatedActualUsd');
  assertAggregateMaps('caller and group/model tier', callerByTier, groupByTier, callerRows.length + groupRows.length);
  const groupByModel = aggregateByKey(groupRows, row => row.Model, 'AllocatedActualUsd');
  const dailyByModel = aggregateByKey(dailyRows, row => row.Model, 'AttributedActualUsd');
  assertAggregateMaps('group/model and daily/model model', groupByModel, dailyByModel, groupRows.length + dailyRows.length);

  const callerModelSet = new Set(callerRows.flatMap(row => row.Models));
  const groupModelSet = new Set(groupRows.map(row => row.Model));
  for (const model of callerModelSet) {
    if (!groupModelSet.has(model)) fail('bundle.callerAttribution.Models', `model ${model} is absent from groupModelAttribution`);
  }

  const detailedActual = sumNumbers(detailedCosts.map(row => row.PreTaxCost));
  const dailyActual = sumNumbers(dailyCosts.map(row => row.PreTaxCost));
  if (detailedActual < -reconciliationTolerance(detailedActual, 0, detailedCosts.length)) {
    fail('bundle.costDetailed', 'has a negative Cost Management total');
  }
  assertMoneyClose('detailed and daily Cost Management actual totals', detailedActual, dailyActual, detailedCosts.length + dailyCosts.length);
  if (callerAttributed > detailedActual + reconciliationTolerance(callerAttributed, detailedActual, attributionRowCount)) {
    fail('attributed actual total', 'must not exceed Cost Management actual beyond reconciliation tolerance');
  }

  const dailyCostByDay = new Map(dailyCosts.map(row => [usageDateKey(row.UsageDate, 'UsageDate'), row.PreTaxCost]));
  for (const [dayKey, amount] of dailyCostByDay) {
    if (amount < -reconciliationTolerance(amount, 0, 1)) fail(`bundle.costDaily ${dayKey}`, 'has a negative daily total');
  }

  return bundle;
}

function aggregateByKey(rows, keySelector, attributedField) {
  const result = new Map();
  for (const row of rows) {
    const key = keySelector(row);
    const entry = result.get(key) || { tokens: 0, reference: [], attributed: [] };
    entry.tokens = sumSafeIntegers([entry.tokens, row.TotalTokens], `${key} token aggregate`);
    if (row.ReferenceEquivalentUsd !== null) entry.reference.push(row.ReferenceEquivalentUsd);
    if (row[attributedField] !== null) entry.attributed.push(row[attributedField]);
    result.set(key, entry);
  }
  for (const entry of result.values()) {
    entry.reference = sumNumbers(entry.reference);
    entry.attributed = sumNumbers(entry.attributed);
  }
  return result;
}

function assertAggregateMaps(location, left, right, rowCount) {
  const leftKeys = [...left.keys()].sort();
  const rightKeys = [...right.keys()].sort();
  if (leftKeys.length !== rightKeys.length || leftKeys.some((key, index) => key !== rightKeys[index])) {
    fail(`${location} keys`, 'do not reconcile');
  }
  for (const key of leftKeys) {
    const leftEntry = left.get(key);
    const rightEntry = right.get(key);
    assertTokenEqual(`${location} ${key} token totals`, leftEntry.tokens, rightEntry.tokens);
    assertMoneyClose(`${location} ${key} reference diagnostic totals`, leftEntry.reference, rightEntry.reference, rowCount);
    assertMoneyClose(`${location} ${key} attributed actual totals`, leftEntry.attributed, rightEntry.attributed, rowCount);
  }
}

function aggregateDistinctCallers(rows) {
  const callers = new Map();
  for (const row of rows) {
    const entry = callers.get(row.CallerId) || {
      callerId: row.CallerId,
      callerName: row.CallerName,
      monthlyTargetUsd: row.MonthlyUsdTarget,
      tiers: new Set(),
      surfaces: new Set(),
      models: new Set(),
      totalTokens: 0,
      referenceValues: [],
      attributedValues: [],
      coverage: new Set(),
      membershipRows: 0
    };
    entry.tiers.add(row.Tier);
    entry.surfaces.add(row.Surface);
    row.Models.forEach(model => entry.models.add(model));
    entry.totalTokens = sumSafeIntegers([entry.totalTokens, row.TotalTokens], `${row.CallerId} token aggregate`);
    if (row.ReferenceEquivalentUsd !== null) entry.referenceValues.push(row.ReferenceEquivalentUsd);
    if (row.AllocatedActualUsd !== null) entry.attributedValues.push(row.AllocatedActualUsd);
    entry.coverage.add(row.Coverage);
    entry.membershipRows += 1;
    callers.set(row.CallerId, entry);
  }
  return [...callers.values()].map(entry => ({
    callerId: entry.callerId,
    callerName: entry.callerName,
    monthlyTargetUsd: entry.monthlyTargetUsd,
    tiers: [...entry.tiers].sort(),
    surfaces: [...entry.surfaces].sort(),
    models: [...entry.models].sort(),
    totalTokens: entry.totalTokens,
    referenceEquivalentUsd: entry.referenceValues.length ? sumNumbers(entry.referenceValues) : null,
    attributedActualUsd: entry.attributedValues.length ? sumNumbers(entry.attributedValues) : null,
    coverage: [...entry.coverage].sort(),
    membershipRows: entry.membershipRows,
    targetUtilizationPercent: entry.attributedValues.length ? 100 * sumNumbers(entry.attributedValues) / entry.monthlyTargetUsd : null
  }));
}

function aggregateCallerHierarchy(rows) {
  const groups = new Map();
  for (const row of rows) {
    const group = groups.get(row.Tier) || { tier: row.Tier, callers: new Map() };
    const caller = group.callers.get(row.CallerId) || {
      callerId: row.CallerId,
      callerName: row.CallerName,
      monthlyTargetUsd: row.MonthlyUsdTarget,
      surfaces: new Set(),
      models: new Set(),
      totalTokens: 0,
      referenceValues: [],
      attributedValues: [],
      coverage: new Set()
    };
    caller.surfaces.add(row.Surface);
    row.Models.forEach(model => caller.models.add(model));
    caller.totalTokens = sumSafeIntegers([caller.totalTokens, row.TotalTokens], `${row.Tier}/${row.CallerId} token aggregate`);
    if (row.ReferenceEquivalentUsd !== null) caller.referenceValues.push(row.ReferenceEquivalentUsd);
    if (row.AllocatedActualUsd !== null) caller.attributedValues.push(row.AllocatedActualUsd);
    caller.coverage.add(row.Coverage);
    group.callers.set(row.CallerId, caller);
    groups.set(row.Tier, group);
  }
  return [...groups.values()].map(group => {
    const callers = [...group.callers.values()].map(caller => ({
      callerId: caller.callerId,
      callerName: caller.callerName,
      monthlyTargetUsd: caller.monthlyTargetUsd,
      surfaces: [...caller.surfaces].sort(),
      models: [...caller.models].sort(),
      totalTokens: caller.totalTokens,
      referenceEquivalentUsd: caller.referenceValues.length ? sumNumbers(caller.referenceValues) : null,
      attributedActualUsd: caller.attributedValues.length ? sumNumbers(caller.attributedValues) : null,
      coverage: [...caller.coverage].sort()
    }));
    return {
      tier: group.tier,
      callers,
      distinctCallerCount: callers.length,
      totalTokens: sumSafeIntegers(callers.map(caller => caller.totalTokens), `${group.tier} token total`),
      referenceEquivalentUsd: callers.some(caller => caller.referenceEquivalentUsd !== null)
        ? sumNumbers(callers.map(caller => caller.referenceEquivalentUsd).filter(value => value !== null))
        : null,
      attributedActualUsd: callers.some(caller => caller.attributedActualUsd !== null)
        ? sumNumbers(callers.map(caller => caller.attributedActualUsd).filter(value => value !== null))
        : null,
      membershipTargetUsd: sumNumbers(callers.map(caller => caller.monthlyTargetUsd))
    };
  });
}

function aggregateModelPortfolio(rows) {
  const models = new Map();
  for (const row of rows) {
    const dayKey = dayKeyFromUtcValue(row.DayUtc, 'DayUtc');
    const entry = models.get(row.Model) || {
      model: row.Model,
      totalTokens: 0,
      referenceValues: [],
      attributedValues: [],
      activeDays: new Set(),
      coverage: new Set()
    };
    entry.totalTokens = sumSafeIntegers([entry.totalTokens, row.TotalTokens], `${row.Model} token aggregate`);
    if (row.ReferenceEquivalentUsd !== null) entry.referenceValues.push(row.ReferenceEquivalentUsd);
    if (row.AttributedActualUsd !== null) entry.attributedValues.push(row.AttributedActualUsd);
    if (row.TotalTokens > 0) entry.activeDays.add(dayKey);
    entry.coverage.add(row.Coverage);
    models.set(row.Model, entry);
  }
  const attributedTotal = sumFieldOrZero(rows, 'AttributedActualUsd');
  return [...models.values()].map(entry => {
    const attributedActualUsd = entry.attributedValues.length ? sumNumbers(entry.attributedValues) : null;
    return {
      model: entry.model,
      totalTokens: entry.totalTokens,
      referenceEquivalentUsd: entry.referenceValues.length ? sumNumbers(entry.referenceValues) : null,
      attributedActualUsd,
      attributedSharePercent: attributedActualUsd !== null && attributedTotal > 0 ? 100 * attributedActualUsd / attributedTotal : null,
      activeDays: [...entry.activeDays].sort(),
      coverage: [...entry.coverage].sort()
    };
  }).sort((left, right) => (right.attributedActualUsd ?? -1) - (left.attributedActualUsd ?? -1) || right.totalTokens - left.totalTokens || left.model.localeCompare(right.model));
}

function buildTrajectory(metadata, costDaily, dailyModelAttribution) {
  const [year, month] = metadata.reportingMonth.split('-').map(Number);
  const daysInMonth = new Date(Date.UTC(year, month, 0)).getUTCDate();
  const fromUtc = parseUtcInstant(metadata.fromUtc, 'metadata.fromUtc');
  const untilUtc = parseUtcInstant(metadata.untilUtcExclusive, 'metadata.untilUtcExclusive');
  const elapsedDays = (untilUtc.getTime() - fromUtc.getTime()) / 86400000;
  const costByDay = new Map(costDaily.map(row => [usageDateKey(row.UsageDate, 'UsageDate'), row.PreTaxCost]));
  const attributedRowsByDay = new Map();
  for (const row of dailyModelAttribution) {
    const key = dayKeyFromUtcValue(row.DayUtc, 'DayUtc');
    const rows = attributedRowsByDay.get(key) || [];
    rows.push(row);
    attributedRowsByDay.set(key, rows);
  }
  let cumulativeActual = 0;
  let cumulativeAttributed = null;
  let cumulativeAttributedPartial = false;
  const days = [];
  for (let day = 1; day <= daysInMonth; day += 1) {
    const key = `${metadata.reportingMonth}-${String(day).padStart(2, '0')}`;
    const dayStart = Date.UTC(year, month - 1, day);
    const observed = dayStart >= fromUtc.getTime() && dayStart < untilUtc.getTime();
    const actualUsd = costByDay.get(key) || 0;
    const attributedRows = attributedRowsByDay.get(key) || [];
    const attributedValues = attributedRows.map(row => row.AttributedActualUsd).filter(value => value !== null);
    const attributedUsd = attributedValues.length ? sumNumbers(attributedValues) : null;
    const attributedPartial = attributedRows.length === 0 || attributedRows.some(row =>
      row.AttributedActualUsd === null || row.Coverage !== 'Attributed actual complete'
    );
    const attributedEvidenceState = attributedUsd === null ? 'unavailable' : (attributedPartial ? 'partial' : 'complete');
    if (observed) {
      cumulativeActual += actualUsd;
      if (attributedPartial) cumulativeAttributedPartial = true;
      if (attributedUsd !== null) cumulativeAttributed = cumulativeAttributed === null ? attributedUsd : cumulativeAttributed + attributedUsd;
    }
    days.push({
      day,
      key,
      observed,
      actualUsd,
      attributedUsd,
      attributedAvailable: attributedUsd !== null,
      attributedPartial,
      attributedEvidenceState,
      cumulativeActualUsd: cumulativeActual,
      cumulativeAttributedUsd: cumulativeAttributed,
      cumulativeAttributedPartial,
      cumulativeAttributedEvidenceState: cumulativeAttributed === null ? 'unavailable' : (cumulativeAttributedPartial ? 'partial' : 'complete')
    });
  }
  const actualTotalUsd = sumNumbers(costDaily.map(row => row.PreTaxCost));
  const attributedTotalUsd = sumNullableField(dailyModelAttribution, 'AttributedActualUsd');
  const peakObserved = days.filter(day => day.observed);
  const attributedPartial = attributedTotalUsd !== null && peakObserved.some(day => day.attributedPartial);
  const peakActualDay = peakObserved.filter(day => costByDay.has(day.key)).reduce(
    (peak, day) => peak === null || day.actualUsd > peak.actualUsd ? day : peak, null
  );
  const peakAttributedDay = peakObserved.filter(day => day.attributedUsd !== null).reduce(
    (peak, day) => peak === null || day.attributedUsd > peak.attributedUsd ? day : peak, null
  );
  return {
    days,
    daysInMonth,
    elapsedDays,
    observedDayCount: peakObserved.length,
    actualTotalUsd,
    attributedTotalUsd,
    attributedPartial,
    attributedEvidenceState: attributedTotalUsd === null ? 'unavailable' : (attributedPartial ? 'partial' : 'complete'),
    projectedActualUsd: elapsedDays > 0 ? actualTotalUsd * daysInMonth / elapsedDays : null,
    projectedAttributedUsd: elapsedDays > 0 && attributedTotalUsd !== null
      ? attributedTotalUsd * daysInMonth / elapsedDays
      : null,
    peakActualDay: peakActualDay ? { dayUtc: peakActualDay.key, valueUsd: peakActualDay.actualUsd } : null,
    peakAttributedDay: peakAttributedDay ? { dayUtc: peakAttributedDay.key, valueUsd: peakAttributedDay.attributedUsd } : null
  };
}

function buildHeatmap(hourlyRows) {
  const cellMap = new Map();
  const recurringHours = new Map();
  let peakBlock = null;
  for (const row of hourlyRows) {
    const cellKey = `${row.LocalDayOfWeek}-${row.LocalHour}`;
    const cell = cellMap.get(cellKey) || { totalTokens: 0, blockCount: 0, invalidValues: 0 };
    cell.totalTokens = sumSafeIntegers([cell.totalTokens, row.TotalTokens], `${cellKey} heatmap total`);
    cell.blockCount += 1;
    cell.invalidValues = sumSafeIntegers([cell.invalidValues, row.InvalidValues], `${cellKey} invalid-value total`);
    cellMap.set(cellKey, cell);
    recurringHours.set(row.LocalHour, sumSafeIntegers([recurringHours.get(row.LocalHour) || 0, row.TotalTokens], `${row.LocalHour} recurring-hour total`));
    if (!peakBlock || row.TotalTokens > peakBlock.TotalTokens ||
        (row.TotalTokens === peakBlock.TotalTokens && `${row.LocalDate}-${String(row.LocalHour).padStart(2, '0')}` < `${peakBlock.LocalDate}-${String(peakBlock.LocalHour).padStart(2, '0')}`)) {
      peakBlock = row;
    }
  }
  const cells = [];
  for (let dayOfWeek = 0; dayOfWeek < 7; dayOfWeek += 1) {
    for (const hour of HEAT_HOURS) {
      const aggregate = cellMap.get(`${dayOfWeek}-${hour}`) || { totalTokens: 0, blockCount: 0, invalidValues: 0 };
      cells.push({ dayOfWeek, hour, ...aggregate });
    }
  }
  let largestRecurringHour = null;
  for (const [hour, totalTokens] of [...recurringHours.entries()].sort((left, right) => left[0] - right[0])) {
    if (!largestRecurringHour || totalTokens > largestRecurringHour.totalTokens) {
      largestRecurringHour = { hour, totalTokens };
    }
  }
  const totalTokens = sumSafeIntegers(hourlyRows.map(row => row.TotalTokens), 'hourly demand total');
  const weekdayBusinessHoursTokens = sumSafeIntegers(hourlyRows
    .filter(row => row.LocalDayOfWeek >= 1 && row.LocalDayOfWeek <= 5 && row.LocalHour >= 8 && row.LocalHour <= 17)
    .map(row => row.TotalTokens), 'weekday business-hours token total');
  return {
    cells,
    maximumCellTokens: Math.max(...cells.map(cell => cell.totalTokens), 0),
    totalTokens,
    weekdayBusinessHoursTokens,
    weekdayBusinessHoursPercent: totalTokens > 0 ? 100 * weekdayBusinessHoursTokens / totalTokens : null,
    largestRecurringHour,
    peakBlock: peakBlock ? {
      localDate: peakBlock.LocalDate,
      dayOfWeek: peakBlock.LocalDayOfWeek,
      hour: peakBlock.LocalHour,
      totalTokens: peakBlock.TotalTokens
    } : null
  };
}

function buildReportModel(bundle) {
  validateBundle(bundle);
  const distinctCallers = aggregateDistinctCallers(bundle.callerAttribution)
    .sort((left, right) => (right.attributedActualUsd ?? -1) - (left.attributedActualUsd ?? -1) || right.totalTokens - left.totalTokens || left.callerId.localeCompare(right.callerId));
  const hierarchy = aggregateCallerHierarchy(bundle.callerAttribution)
    .sort((left, right) => (right.attributedActualUsd ?? -1) - (left.attributedActualUsd ?? -1) || left.tier.localeCompare(right.tier));
  hierarchy.forEach(group => group.callers.sort((left, right) => (right.attributedActualUsd ?? -1) - (left.attributedActualUsd ?? -1) || left.callerId.localeCompare(right.callerId)));
  const actualCostUsd = sumNumbers(bundle.costDetailed.map(row => row.PreTaxCost));
  const attributedActualUsd = sumNullableField(bundle.callerAttribution, 'AllocatedActualUsd');
  const referenceDiagnosticUsd = sumNullableField(bundle.callerAttribution, 'ReferenceEquivalentUsd');
  const distinctCallerTargetUsd = sumNumbers(distinctCallers.map(caller => caller.monthlyTargetUsd));
  const membershipTargetUsd = sumNumbers(hierarchy.map(group => group.membershipTargetUsd));
  const modelPortfolio = aggregateModelPortfolio(bundle.dailyModelAttribution);
  const heatmap = buildHeatmap(bundle.hourlyDemand);
  const trajectory = buildTrajectory(bundle.metadata, bundle.costDaily, bundle.dailyModelAttribution);
  const projectedTargetUtilizationPercent = distinctCallerTargetUsd > 0 && trajectory.projectedAttributedUsd !== null
    ? 100 * trajectory.projectedAttributedUsd / distinctCallerTargetUsd
    : null;
  return {
    bundle,
    distinctCallers,
    hierarchy,
    modelPortfolio,
    heatmap,
    trajectory,
    insights: {
      projectedAttributedUsd: trajectory.projectedAttributedUsd,
      projectedTargetUtilizationPercent,
      costAttributionAlignmentPercent: actualCostUsd > 0 && attributedActualUsd !== null ? 100 * attributedActualUsd / actualCostUsd : null,
      unattributedActualUsd: attributedActualUsd === null ? null : Math.max(0, actualCostUsd - attributedActualUsd),
      leadingModel: modelPortfolio.find(model => model.attributedActualUsd !== null) || null,
      weekdayBusinessHoursTokens: heatmap.weekdayBusinessHoursTokens,
      weekdayBusinessHoursPercent: heatmap.weekdayBusinessHoursPercent,
      elapsedMonthPercent: 100 * trajectory.elapsedDays / trajectory.daysInMonth
    },
    totals: {
      actualCostUsd,
      attributedActualUsd,
      referenceDiagnosticUsd,
      distinctCallerTargetUsd,
      membershipTargetUsd,
      totalTokens: sumSafeIntegers(bundle.callerAttribution.map(row => row.TotalTokens), 'report token total'),
      reconciliationPercent: actualCostUsd > 0 && attributedActualUsd !== null ? 100 * attributedActualUsd / actualCostUsd : null,
      targetUtilizationPercent: distinctCallerTargetUsd > 0 && attributedActualUsd !== null ? 100 * attributedActualUsd / distinctCallerTargetUsd : null
    }
  };
}

function escapeHtml(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
}

function machineNumber(value, digits = 12) {
  if (value === null || value === undefined || !Number.isFinite(value)) return '';
  const rounded = Number(value.toFixed(digits));
  return String(Object.is(rounded, -0) ? 0 : rounded);
}

function machineAttribute(value, digits = 12) {
  return escapeHtml(machineNumber(value, digits));
}

function money(value, maximumFractionDigits = 2) {
  if (value === null || value === undefined || !Number.isFinite(value)) return 'Not available';
  return new Intl.NumberFormat('en-US', {
    style: 'currency',
    currency: 'USD',
    minimumFractionDigits: 2,
    maximumFractionDigits
  }).format(value);
}

function number(value, maximumFractionDigits = 0) {
  if (value === null || value === undefined || !Number.isFinite(value)) return 'Not available';
  return new Intl.NumberFormat('en-US', { maximumFractionDigits }).format(value);
}

function compactTokens(value) {
  if (value >= 1_000_000_000) return `${number(value / 1_000_000_000, 1)}B`;
  if (value >= 1_000_000) return `${number(value / 1_000_000, 1)}M`;
  if (value >= 1_000) return `${number(value / 1_000, 1)}K`;
  return number(value);
}

function formatHour(hour) {
  const suffix = hour < 12 ? 'AM' : 'PM';
  const clock = hour % 12 || 12;
  return `${clock}:00 ${suffix}`;
}

function formatHourRange(hour) {
  return `${formatHour(hour)}–${formatHour((hour + 1) % 24)}`;
}

function monthLabel(reportingMonth) {
  const [year, month] = reportingMonth.split('-').map(Number);
  return new Intl.DateTimeFormat('en-US', { month: 'long', year: 'numeric', timeZone: 'UTC' }).format(new Date(Date.UTC(year, month - 1, 1)));
}

function formatUtc(value) {
  const date = parseUtcInstant(value, 'timestamp');
  return new Intl.DateTimeFormat('en-US', {
    year: 'numeric', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', second: '2-digit', timeZone: 'UTC', timeZoneName: 'short'
  }).format(date);
}

function formatLocalCutoff(value, timeZone) {
  const date = parseUtcInstant(value, 'timestamp');
  return new Intl.DateTimeFormat('en-US', {
    year: 'numeric', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone, timeZoneName: 'short'
  }).format(date);
}

function progressBar(percent, label) {
  if (percent === null || !Number.isFinite(percent)) {
    return `<div class="progress" role="progressbar" aria-label="${escapeHtml(label)} unavailable"><span style="width:0%"></span></div>`;
  }
  const width = Math.max(0, Math.min(100, percent));
  const tone = percent >= 100 ? 'danger' : percent >= 75 ? 'warning' : 'healthy';
  return `<div class="progress ${tone}" role="progressbar" aria-label="${escapeHtml(label)}" aria-valuenow="${machineNumber(percent, 4)}" aria-valuemin="0" aria-valuemax="100"><span style="width:${machineNumber(width, 4)}%"></span></div>`;
}

function renderDonut({ id, title, numerator, denominator, numeratorLabel, denominatorLabel, color }) {
  const percent = denominator > 0 && numerator !== null ? 100 * numerator / denominator : null;
  const bounded = percent === null ? 0 : Math.max(0, Math.min(100, percent));
  const filterId = `donut-shadow-${String(id).toLowerCase().replace(/[^a-z0-9_-]/g, '-')}`;
  return `<article class="donut-card" data-donut-summary="${escapeHtml(id)}" data-numerator-usd="${machineNumber(numerator)}" data-denominator-usd="${machineNumber(denominator)}" data-percent="${machineNumber(percent)}">
    <div class="donut-visual">
      <svg class="donut" viewBox="0 0 140 140" role="img" aria-label="${escapeHtml(title)}: ${percent === null ? 'not available' : `${number(percent, 1)} percent`}">
        <defs><filter id="${filterId}" x="-35%" y="-35%" width="180%" height="190%"><feDropShadow dx="0" dy="8" stdDeviation="6" flood-color="#102a43" flood-opacity=".28"/></filter></defs>
        <ellipse cx="70" cy="121" rx="43" ry="8" class="donut-ground-shadow"></ellipse>
        <g filter="url(#${filterId})">
          <circle cx="70" cy="70" r="48" pathLength="100" class="donut-track donut-track-depth"></circle>
          <circle cx="70" cy="66" r="48" pathLength="100" class="donut-track"></circle>
          <circle cx="70" cy="66" r="48" pathLength="100" class="donut-value donut-value-depth" style="stroke:${color}" stroke-dasharray="${machineNumber(bounded, 4)} ${machineNumber(100 - bounded, 4)}"></circle>
          <circle cx="70" cy="62" r="48" pathLength="100" class="donut-value" style="stroke:${color}" stroke-dasharray="${machineNumber(bounded, 4)} ${machineNumber(100 - bounded, 4)}"></circle>
          <circle cx="70" cy="62" r="36" class="donut-face"></circle>
        </g>
        <text x="70" y="61" text-anchor="middle" class="donut-percent">${percent === null ? 'N/A' : `${number(percent, 1)}%`}</text>
        <text x="70" y="79" text-anchor="middle" class="donut-caption">${escapeHtml(id)}</text>
      </svg>
    </div>
    <div class="donut-copy"><h3>${escapeHtml(title)}</h3><p><strong>${money(numerator)}</strong> ${escapeHtml(numeratorLabel)}</p><p class="muted">of ${money(denominator)} ${escapeHtml(denominatorLabel)}</p></div>
  </article>`;
}

function renderTopTen(callers) {
  const top = callers.slice(0, 10);
  return top.map((caller, index) => {
    const percent = caller.targetUtilizationPercent;
    const width = percent === null ? 0 : Math.max(0, Math.min(100, percent));
    return `<div class="top-caller" data-caller-id="${escapeHtml(caller.callerId)}" data-actual="${machineAttribute(caller.attributedActualUsd)}" data-target="${machineAttribute(caller.monthlyTargetUsd)}" data-percent="${machineAttribute(percent)}" data-top-ten-row="true" data-rank="${escapeHtml(index + 1)}" data-caller-name="${escapeHtml(caller.callerName)}" data-total-tokens="${escapeHtml(caller.totalTokens)}" data-attributed-actual-usd="${machineAttribute(caller.attributedActualUsd)}" data-reference-diagnostic-usd="${machineAttribute(caller.referenceEquivalentUsd)}" data-monthly-target-usd="${machineAttribute(caller.monthlyTargetUsd)}" data-target-utilization-percent="${machineAttribute(percent)}">
      <div class="bar-label"><span><b>${index + 1}. ${escapeHtml(caller.callerName)}</b><code>${escapeHtml(caller.callerId)}</code></span><span>${money(caller.attributedActualUsd)}<small>${percent === null ? 'N/A' : `${number(percent, 1)}% of own target`}</small></span></div>
      <div class="top-bar" aria-label="${escapeHtml(caller.callerName)} target utilization"><span style="width:${machineNumber(width, 4)}%"></span></div>
    </div>`;
  }).join('\n');
}

function niceCeiling(value) {
  if (!(value > 0)) return 1;
  const magnitude = 10 ** Math.floor(Math.log10(value));
  return Math.ceil(value / (magnitude / 2)) * (magnitude / 2);
}

function renderTrajectory(trajectory, reportingMonth) {
  const width = 1120;
  const height = 390;
  const left = 76;
  const right = 42;
  const top = 28;
  const plotBottom = 236;
  const miniTop = 286;
  const miniBottom = 340;
  const plotWidth = width - left - right;
  const observed = trajectory.days.filter(day => day.observed);
  const current = observed[observed.length - 1];
  const x = elapsed => left + (elapsed / trajectory.daysInMonth) * plotWidth;
  const cumulativeX = day => x(Math.min(day.day, trajectory.elapsedDays));
  const maximum = niceCeiling(Math.max(
    trajectory.projectedActualUsd || 0,
    trajectory.projectedAttributedUsd || 0,
    current ? current.cumulativeActualUsd : 0,
    current ? current.cumulativeAttributedUsd : 0,
    1
  ) * 1.08);
  const y = value => plotBottom - (Math.max(0, value) / maximum) * (plotBottom - top);
  const makePath = field => {
    let drawing = false;
    return observed.map(day => {
      if (day[field] === null) {
        drawing = false;
        return '';
      }
      const command = drawing ? 'L' : 'M';
      drawing = true;
      return `${command}${cumulativeX(day).toFixed(2)},${y(day[field]).toFixed(2)}`;
    }).filter(Boolean).join(' ');
  };
  const actualPath = makePath('cumulativeActualUsd');
  const attributedPath = makePath('cumulativeAttributedUsd');
  const ticks = Array.from({ length: 5 }, (_, index) => maximum * index / 4);
  const grid = ticks.map(value => `<g><line x1="${left}" y1="${y(value)}" x2="${width - right}" y2="${y(value)}" class="chart-grid"></line><text x="${left - 10}" y="${y(value) + 4}" text-anchor="end" class="axis-label">${escapeHtml(money(value))}</text></g>`).join('');
  const dailyMaximum = Math.max(...observed.flatMap(day => [day.actualUsd, day.attributedUsd === null ? 0 : day.attributedUsd]), 1);
  const barWidth = Math.max(4, Math.min(11, plotWidth / trajectory.daysInMonth * 0.34));
  const dailyBars = observed.map(day => {
    const center = cumulativeX(day);
    const actualHeight = Math.max(0, day.actualUsd) / dailyMaximum * (miniBottom - miniTop);
    const attributedHeight = day.attributedUsd === null ? null : Math.max(0, day.attributedUsd) / dailyMaximum * (miniBottom - miniTop);
    const cumulativeTitle = day.cumulativeAttributedUsd === null
      ? 'cumulative attributed actual unavailable'
      : `cumulative attributed actual ${money(day.cumulativeAttributedUsd)}${day.cumulativeAttributedPartial ? ' (partial evidence)' : ''}`;
    return `<g class="daily-point" data-day="${escapeHtml(day.key.replaceAll('-', ''))}" data-cost="${machineAttribute(day.actualUsd)}" data-attributed="${machineAttribute(day.attributedUsd)}" data-daily-bar="true" data-day-utc="${escapeHtml(day.key)}" data-cost-management-actual-usd="${machineAttribute(day.actualUsd)}" data-attributed-actual-usd="${machineAttribute(day.attributedUsd)}" data-attributed-value-available="${escapeHtml(day.attributedAvailable)}" data-attributed-partial="${escapeHtml(day.attributedPartial)}" data-attributed-evidence-state="${escapeHtml(day.attributedEvidenceState)}" data-cumulative-attributed-usd="${machineAttribute(day.cumulativeAttributedUsd)}" data-cumulative-attributed-partial="${escapeHtml(day.cumulativeAttributedPartial)}" data-cumulative-attributed-evidence-state="${escapeHtml(day.cumulativeAttributedEvidenceState)}">
      <title>${escapeHtml(`${day.key}: Cost Management actual ${money(day.actualUsd)}, attributed actual ${money(day.attributedUsd)}; ${cumulativeTitle}`)}</title>
      <rect data-series="cost-management-actual" x="${(center - barWidth).toFixed(2)}" y="${(miniBottom - actualHeight).toFixed(2)}" width="${barWidth.toFixed(2)}" height="${actualHeight.toFixed(2)}" rx="2" class="daily-actual"></rect>
      ${attributedHeight === null ? '' : `<rect data-series="attributed-actual" x="${center.toFixed(2)}" y="${(miniBottom - attributedHeight).toFixed(2)}" width="${barWidth.toFixed(2)}" height="${attributedHeight.toFixed(2)}" rx="2" class="daily-attributed"></rect>`}
    </g>`;
  }).join('');
  const labelDays = [...new Set([1, 5, 10, 15, 20, 25, trajectory.daysInMonth].filter(day => day <= trajectory.daysInMonth))];
  const dayLabels = labelDays.map(day => `<text x="${x(day)}" y="368" text-anchor="middle" class="axis-label">${day}</text>`).join('');
  const currentX = x(trajectory.elapsedDays);
  const monthEndX = x(trajectory.daysInMonth);
  return `<svg class="trajectory-chart" viewBox="0 0 ${width} ${height}" role="img" aria-label="Cumulative Cost Management actual and attributed actual with directional straight-line month-end run-rate" data-attributed-total="${machineAttribute(trajectory.attributedTotalUsd)}" data-cost-total="${machineAttribute(trajectory.actualTotalUsd)}" data-projected-attributed="${machineAttribute(trajectory.projectedAttributedUsd)}" data-trajectory="monthly-actual-vs-attributed" data-actual-total-usd="${machineAttribute(trajectory.actualTotalUsd)}" data-attributed-total-usd="${machineAttribute(trajectory.attributedTotalUsd)}" data-attributed-partial="${escapeHtml(trajectory.attributedPartial)}" data-attributed-evidence-state="${escapeHtml(trajectory.attributedEvidenceState)}" data-projected-actual-usd="${machineAttribute(trajectory.projectedActualUsd)}" data-projected-attributed-usd="${machineAttribute(trajectory.projectedAttributedUsd)}" data-projected-attributed-partial="${escapeHtml(trajectory.attributedPartial)}" data-current-cumulative-attributed-usd="${machineAttribute(current.cumulativeAttributedUsd)}" data-current-cumulative-attributed-partial="${escapeHtml(current.cumulativeAttributedPartial)}" data-current-cumulative-attributed-evidence-state="${escapeHtml(current.cumulativeAttributedEvidenceState)}" data-elapsed-days="${machineAttribute(trajectory.elapsedDays)}" data-month-days="${escapeHtml(trajectory.daysInMonth)}" data-projection-kind="directional-not-forecast">
    ${grid}
    <path d="${actualPath}" class="actual-line"></path>
    ${attributedPath ? `<path d="${attributedPath}" class="attributed-line"></path>` : ''}
    <line x1="${currentX}" y1="${y(current.cumulativeActualUsd)}" x2="${monthEndX}" y2="${y(trajectory.projectedActualUsd)}" class="actual-projection"></line>
    ${trajectory.projectedAttributedUsd !== null && current.cumulativeAttributedUsd !== null ? `<line x1="${currentX}" y1="${y(current.cumulativeAttributedUsd)}" x2="${monthEndX}" y2="${y(trajectory.projectedAttributedUsd)}" class="attributed-projection"></line>` : ''}
    <line x1="${currentX}" y1="${top}" x2="${currentX}" y2="${miniBottom}" class="cutoff-line"></line>
    <circle cx="${currentX}" cy="${y(current.cumulativeActualUsd)}" r="5" class="actual-dot"></circle>
    ${current.cumulativeAttributedUsd !== null ? `<circle cx="${currentX}" cy="${y(current.cumulativeAttributedUsd)}" r="5" class="attributed-dot"></circle>` : ''}
    <text x="${left}" y="272" class="mini-title">DAILY BARS · COST MANAGEMENT ACTUAL / ATTRIBUTED ACTUAL</text>
    <defs><clipPath id="daily-bars-cutoff-clip" class="daily-bars-cutoff-clip" data-cutoff-x="${currentX.toFixed(2)}"><rect x="${left}" y="${miniTop}" width="${(currentX - left).toFixed(2)}" height="${miniBottom - miniTop}"></rect></clipPath></defs>
    <g clip-path="url(#daily-bars-cutoff-clip)">${dailyBars}</g>
    <line x1="${left}" y1="${miniBottom}" x2="${width - right}" y2="${miniBottom}" class="mini-axis"></line>
    ${dayLabels}
    <text x="${width - right}" y="385" text-anchor="end" class="axis-caption">${escapeHtml(monthLabel(reportingMonth))} · UTC day</text>
  </svg>`;
}

function renderModelPortfolio(models, attributedTotal) {
  return models.map((model, index) => {
    const share = model.attributedSharePercent;
    const width = share === null ? 0 : Math.max(0, Math.min(100, share));
    return `<tr class="model-row" data-model="${escapeHtml(model.model)}" data-attributed="${machineAttribute(model.attributedActualUsd)}" data-share="${machineAttribute(share)}" data-tokens="${escapeHtml(model.totalTokens)}" data-active-days="${escapeHtml(model.activeDays.length)}" data-model-row="true" data-rank="${escapeHtml(index + 1)}" data-total-tokens="${escapeHtml(model.totalTokens)}" data-reference-diagnostic-usd="${machineAttribute(model.referenceEquivalentUsd)}" data-attributed-actual-usd="${machineAttribute(model.attributedActualUsd)}" data-attributed-share-percent="${machineAttribute(share)}">
      <td><span class="model-rank">${index + 1}</span><b>${escapeHtml(model.model)}</b><small>${escapeHtml(model.coverage.join(' · '))}</small></td>
      <td>${compactTokens(model.totalTokens)}</td>
      <td>${money(model.referenceEquivalentUsd)}</td>
      <td><b>${money(model.attributedActualUsd)}</b><div class="matrix-bar" aria-label="${escapeHtml(model.model)} attributed share"><span style="width:${machineNumber(width, 4)}%"></span></div></td>
      <td>${share === null || attributedTotal <= 0 ? 'Not available' : `${number(share, 2)}%`}</td>
      <td>${model.activeDays.length}</td>
    </tr>`;
  }).join('\n');
}

function heatColor(totalTokens, maximum) {
  const intensity = maximum > 0 ? Math.sqrt(totalTokens / maximum) : 0;
  const start = [239, 246, 255];
  const end = [13, 67, 153];
  const channel = index => Math.round(start[index] + (end[index] - start[index]) * intensity);
  return { background: `rgb(${channel(0)}, ${channel(1)}, ${channel(2)})`, lightText: intensity > 0.58 };
}

function renderHeatmap(heatmap, localTimeZone, cutoffUtc) {
  const byKey = new Map(heatmap.cells.map(cell => [`${cell.dayOfWeek}-${cell.hour}`, cell]));
  const headings = HEAT_HOURS.map(hour => `<div class="heat-heading">${escapeHtml(formatHour(hour).replace(':00 ', ''))}</div>`).join('');
  const rows = DAY_NAMES.map((dayName, dayOfWeek) => {
    const cells = HEAT_HOURS.map(hour => {
      const cell = byKey.get(`${dayOfWeek}-${hour}`);
      const color = heatColor(cell.totalTokens, heatmap.maximumCellTokens);
      return `<div class="heat-cell${color.lightText ? ' light' : ''}" data-day="${escapeHtml(dayOfWeek)}" data-hour="${escapeHtml(hour)}" data-tokens="${escapeHtml(cell.totalTokens)}" data-heat-cell="true" data-day-of-week="${escapeHtml(dayOfWeek)}" data-day-name="${escapeHtml(dayName)}" data-local-hour="${escapeHtml(hour)}" data-total-tokens="${escapeHtml(cell.totalTokens)}" data-matching-blocks="${escapeHtml(cell.blockCount)}" data-invalid-values="${escapeHtml(cell.invalidValues)}" style="background:${color.background}" title="${escapeHtml(`${dayName} ${formatHourRange(hour)}: ${number(cell.totalTokens)} cumulative tokens across ${cell.blockCount} matching blocks`)}"><span>${cell.totalTokens ? compactTokens(cell.totalTokens) : '—'}</span><small>${cell.blockCount} block${cell.blockCount === 1 ? '' : 's'}</small></div>`;
    }).join('');
    return `<div class="heat-day${dayOfWeek >= 1 && dayOfWeek <= 5 ? ' workday' : ''}">${dayName.slice(0, 3)}</div>${cells}`;
  }).join('');
  const recurring = heatmap.largestRecurringHour;
  const peak = heatmap.peakBlock;
  return `<div class="heatmap" role="img" aria-label="Month-to-date cumulative token totals by local weekday and hour">
    <div></div>${headings}${rows}
  </div>
  <div class="heat-insights">
    <article data-largest-recurring-hour="true" data-local-hour="${recurring.hour}" data-total-tokens="${recurring.totalTokens}"><span>Largest cumulative recurring hour</span><b>${escapeHtml(formatHourRange(recurring.hour))}</b><strong>${number(recurring.totalTokens)} tokens</strong><small>All supplied dates combined for this local hour.</small></article>
    <article data-largest-single-hour-block="true" data-local-date="${peak.localDate}" data-local-hour="${peak.hour}" data-total-tokens="${peak.totalTokens}"><span>Largest single one-hour block</span><b>${escapeHtml(`${peak.localDate} · ${DAY_NAMES[peak.dayOfWeek]} · ${formatHourRange(peak.hour)}`)}</b><strong>${number(peak.totalTokens)} tokens</strong><small>The peak block is not the data cutoff.</small></article>
    <article><span>Exclusive data cutoff</span><b>${escapeHtml(formatLocalCutoff(cutoffUtc, localTimeZone))}</b><strong>${escapeHtml(localTimeZone)}</strong><small>The peak block is not the data cutoff.</small></article>
  </div>`;
}

function renderHierarchy(model) {
  const distinctById = new Map(model.distinctCallers.map(caller => [caller.callerId, caller]));
  const rows = [];
  for (const group of model.hierarchy) {
    const groupPercent = group.membershipTargetUsd > 0 && group.attributedActualUsd !== null
      ? 100 * group.attributedActualUsd / group.membershipTargetUsd
      : null;
    const groupRemaining = group.attributedActualUsd === null
      ? null
      : Math.max(0, group.membershipTargetUsd - group.attributedActualUsd);
    rows.push(`<tr class="group-row" data-group="${escapeHtml(group.tier)}" data-actual="${machineAttribute(group.attributedActualUsd)}" data-target="${machineAttribute(group.membershipTargetUsd)}" data-percent="${machineAttribute(groupPercent)}" data-remaining="${machineAttribute(groupRemaining)}" data-group-row="true" data-tier="${escapeHtml(group.tier)}" data-distinct-callers="${escapeHtml(group.distinctCallerCount)}" data-total-tokens="${escapeHtml(group.totalTokens)}" data-reference-diagnostic-usd="${machineAttribute(group.referenceEquivalentUsd)}" data-attributed-actual-usd="${machineAttribute(group.attributedActualUsd)}" data-membership-target-usd="${machineAttribute(group.membershipTargetUsd)}" data-target-utilization-percent="${machineAttribute(groupPercent)}" data-target-additivity="non-additive">
      <td><b>${escapeHtml(group.tier)}</b><small>Group membership rollup</small></td><td>${group.distinctCallerCount}</td><td>${compactTokens(group.totalTokens)}</td><td>${money(group.referenceEquivalentUsd)}</td><td><b>${money(group.attributedActualUsd)}</b></td><td>${money(group.membershipTargetUsd)}<small>non-additive</small></td><td>${groupPercent === null ? 'Not available' : `${number(groupPercent, 2)}%`}${progressBar(groupPercent, `${group.tier} membership target utilization`)}</td><td>Group aggregate</td>
    </tr>`);
    for (const caller of group.callers) {
      const identity = distinctById.get(caller.callerId);
      const identityPercent = identity.targetUtilizationPercent;
      const identityRemaining = identity.attributedActualUsd === null
        ? null
        : Math.max(0, identity.monthlyTargetUsd - identity.attributedActualUsd);
      const spansGroups = identity.tiers.length > 1;
      rows.push(`<tr class="caller-row" data-caller-id="${escapeHtml(caller.callerId)}" data-actual="${machineAttribute(identity.attributedActualUsd)}" data-target="${machineAttribute(identity.monthlyTargetUsd)}" data-percent="${machineAttribute(identityPercent)}" data-remaining="${machineAttribute(identityRemaining)}" data-caller-row="true" data-tier="${escapeHtml(group.tier)}" data-caller-name="${escapeHtml(caller.callerName)}" data-surfaces="${escapeHtml(caller.surfaces.join('|'))}" data-models="${escapeHtml(caller.models.join('|'))}" data-total-tokens="${escapeHtml(caller.totalTokens)}" data-reference-diagnostic-usd="${machineAttribute(caller.referenceEquivalentUsd)}" data-membership-attributed-actual-usd="${machineAttribute(caller.attributedActualUsd)}" data-identity-attributed-actual-usd="${machineAttribute(identity.attributedActualUsd)}" data-monthly-target-usd="${machineAttribute(caller.monthlyTargetUsd)}" data-target-utilization-percent="${machineAttribute(identityPercent)}" data-coverage="${escapeHtml(caller.coverage.join('|'))}">
        <td><b>${escapeHtml(caller.callerName)}</b><code>${escapeHtml(caller.callerId)}</code><small>${escapeHtml(caller.surfaces.join(' · '))} · ${escapeHtml(caller.models.join(' · '))}</small></td><td>1</td><td>${compactTokens(caller.totalTokens)}</td><td>${money(caller.referenceEquivalentUsd)}</td><td>${money(caller.attributedActualUsd)}${spansGroups ? `<small>${money(identity.attributedActualUsd)} identity total across ${identity.tiers.length} groups</small>` : ''}</td><td>${money(caller.monthlyTargetUsd)}<small>own stable-identity target</small></td><td>${identityPercent === null ? 'Not available' : `${number(identityPercent, 2)}%`}${progressBar(identityPercent, `${caller.callerName} own-target utilization`)}</td><td>${escapeHtml(caller.coverage.join(' · '))}</td>
      </tr>`);
    }
  }
  return rows.join('\n');
}

function prettyMetadata(value) {
  return escapeHtml(JSON.stringify(value, null, 2));
}

function renderHtml(bundle) {
  const model = buildReportModel(bundle);
  const { metadata } = bundle;
  const { totals } = model;
  const completeCallerRows = bundle.callerAttribution.filter(row => row.Coverage === 'Allocated actual complete').length;
  const topTen = renderTopTen(model.distinctCallers);
  const trajectory = renderTrajectory(model.trajectory, metadata.reportingMonth);
  const heatmap = renderHeatmap(model.heatmap, metadata.localTimeZone, metadata.untilUtcExclusive);
  const hierarchyRows = renderHierarchy(model);
  const modelRows = renderModelPortfolio(model.modelPortfolio, totals.attributedActualUsd);
  const month = monthLabel(metadata.reportingMonth);
  const currentPacePercent = totals.targetUtilizationPercent;
  const projectedPacePercent = model.insights.projectedTargetUtilizationPercent;
  const leadingModel = model.insights.leadingModel;
  const peakAttributedDay = model.trajectory.peakAttributedDay;
  const peakActualDay = model.trajectory.peakActualDay;
  const attributedPartial = model.trajectory.attributedPartial;
  const projectionDirection = attributedPartial
    ? 'directional from partial evidence; missing values are excluded, not zero-filled; not a forecast'
    : 'straight-line directional; not a forecast';
  const projectionQualification = attributedPartial
    ? ' Partial evidence uses available non-null attributed values only; missing values are excluded, not zero-filled.'
    : '';
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="report-donut-layout" content="left-chart-centered-copy-dimensional">
<meta name="report-print-layout" content="letter-landscape-fixed-table">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
<title>${escapeHtml(metadata.reportTitle)}</title>
<style>
:root{--ink:#102a43;--muted:#627d98;--line:#d9e2ec;--paper:#fff;--canvas:#edf3f8;--navy:#102a56;--blue:#0b69d1;--cyan:#13b8c8;--purple:#6941c6;--green:#0b846b;--amber:#d97706;--red:#c2413b}*{box-sizing:border-box}html{background:var(--canvas);color:var(--ink);font-family:"Segoe UI",Inter,Arial,sans-serif;font-size:15px}body{margin:0}.report{max-width:1320px;margin:0 auto;background:var(--paper);box-shadow:0 24px 70px rgba(16,42,67,.16)}.classification{position:sticky;top:0;z-index:5;display:flex;gap:18px;align-items:center;padding:12px 42px;background:#7f1d1d;color:#fff;border-bottom:4px solid #fca5a5;letter-spacing:.02em}.classification strong{font-size:.88rem;white-space:nowrap}.classification span{font-size:.82rem;line-height:1.35}.hero{padding:54px 48px 44px;color:#fff;background:radial-gradient(circle at 82% 20%,rgba(19,184,200,.42),transparent 27%),linear-gradient(135deg,#071c3c,#123f78 58%,#0a6d82)}.eyebrow{margin:0 0 12px;text-transform:uppercase;letter-spacing:.16em;font-weight:700;font-size:.76rem;color:#a5f3fc}.hero h1{max-width:900px;margin:0;font-size:2.7rem;line-height:1.05;letter-spacing:-.035em}.hero-meta{display:flex;flex-wrap:wrap;gap:12px;margin-top:26px}.hero-meta span{padding:8px 12px;border:1px solid rgba(255,255,255,.28);border-radius:999px;background:rgba(255,255,255,.08);font-size:.8rem}.content{padding:34px 42px 54px}.section{margin-top:34px}.section:first-child{margin-top:0}.section-head{display:flex;justify-content:space-between;gap:20px;align-items:flex-end;margin-bottom:14px}.section-head h2{margin:0;font-size:1.45rem;letter-spacing:-.02em}.section-head p{max-width:760px;margin:5px 0 0;color:var(--muted);line-height:1.5}.badge{display:inline-flex;align-items:center;padding:7px 10px;border-radius:999px;background:#dbeafe;color:#174ea6;font-weight:800;font-size:.72rem;letter-spacing:.06em;white-space:nowrap}.badge.warning{background:#fff3cd;color:#8a4b08}.kpis{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px}.kpi{padding:18px;border:1px solid var(--line);border-radius:15px;background:linear-gradient(145deg,#fff,#f6f9fc);box-shadow:0 8px 22px rgba(16,42,67,.07)}.kpi span{display:block;color:var(--muted);font-size:.76rem;font-weight:700;text-transform:uppercase;letter-spacing:.06em}.kpi b{display:block;margin-top:8px;font-size:1.65rem;letter-spacing:-.04em}.kpi small{display:block;margin-top:7px;color:var(--muted);line-height:1.35}.summary-grid{display:grid;grid-template-columns:minmax(0,.92fr) minmax(0,1.5fr);gap:18px;align-items:stretch}.donuts{display:grid;grid-template-rows:repeat(2,minmax(0,1fr));gap:14px}.donut-card{display:grid;grid-template-columns:minmax(138px,42%) minmax(0,1fr);min-height:174px;align-items:stretch;overflow:hidden;padding:14px 17px 14px 10px;border:1px solid #d5e0ea;border-radius:18px;background:radial-gradient(circle at 19% 28%,rgba(19,184,200,.13),transparent 38%),linear-gradient(145deg,#fff,#f6f9fc);box-shadow:0 12px 28px rgba(16,42,67,.1),inset 0 1px 0 rgba(255,255,255,.9)}.donut-visual{display:flex;align-items:center;justify-content:center;min-width:0}.donut{display:block;width:min(100%,156px);height:auto;overflow:visible}.donut-track{fill:none;stroke:#e6edf5;stroke-width:15}.donut-track-depth{stroke:#c9d5e1;transform:translateY(4px)}.donut-value{fill:none;stroke-width:15;stroke-linecap:round;transform:rotate(-90deg);transform-origin:70px 62px}.donut-value-depth{opacity:.38;transform:translateY(4px) rotate(-90deg)}.donut-face{fill:#fbfdff;stroke:rgba(16,42,67,.06);stroke-width:1}.donut-ground-shadow{fill:rgba(16,42,67,.12);filter:blur(2px)}.donut text{fill:var(--ink)}.donut-percent{font-size:19px;font-weight:850;letter-spacing:-.04em}.donut-caption{font-size:8px;text-transform:uppercase;letter-spacing:.12em;fill:var(--muted)!important}.donut-copy{display:flex;min-width:0;flex-direction:column;justify-content:center;padding:8px 0 8px 12px;border-left:1px solid rgba(16,42,67,.08)}.donut-card h3{margin:0 0 10px;font-size:1rem;line-height:1.28}.donut-card p{margin:3px 0;line-height:1.35}.donut-card strong{font-size:1.08rem;color:var(--navy)}.muted{color:var(--muted)}.top-ten-card,.chart-card,.heat-card,.table-card,.provenance{padding:20px;border:1px solid var(--line);border-radius:16px;background:#fff;box-shadow:0 8px 24px rgba(16,42,67,.05)}.top-ten-card h3,.chart-card h3,.heat-card h3,.table-card h3{margin:0}.top-list{display:grid;gap:11px;margin-top:15px}.bar-label{display:flex;justify-content:space-between;gap:16px;align-items:end;font-size:.82rem}.bar-label span{display:flex;flex-direction:column;min-width:0}.bar-label span:last-child{text-align:right;flex:none}.bar-label code{margin-top:2px;overflow-wrap:anywhere;color:var(--muted);font-size:.7rem}.bar-label small{color:var(--muted);font-size:.68rem}.top-bar{height:8px;margin-top:5px;overflow:hidden;border-radius:999px;background:#e7eef7}.top-bar span{display:block;height:100%;border-radius:inherit;background:linear-gradient(90deg,var(--cyan),var(--blue))}.legend{display:flex;flex-wrap:wrap;gap:16px;margin:10px 0 2px;color:var(--muted);font-size:.78rem}.legend i{display:inline-block;width:24px;height:4px;margin-right:6px;vertical-align:middle;border-radius:4px}.legend .actual{background:var(--purple)}.legend .attributed{background:var(--cyan)}.legend .projection{height:0;border-top:2px dashed var(--muted)}.directional{margin:10px 0 0;padding:10px 13px;border-left:4px solid var(--amber);background:#fff8e8;color:#70430a;font-weight:650}.insight-ribbon{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin:0 0 12px}.insight-card{min-width:0;padding:12px 13px;border:1px solid #c9d8e8;border-radius:12px;background:linear-gradient(145deg,#f8fbff,#eef5fb);break-inside:avoid}.insight-card span{display:block;color:var(--muted);font-size:.65rem;font-weight:800;letter-spacing:.055em;text-transform:uppercase}.insight-card b{display:block;margin:5px 0 4px;color:var(--navy);font-size:1.35rem;line-height:1.05;letter-spacing:-.03em}.insight-card small{display:block;color:var(--muted);font-size:.69rem;line-height:1.3}.insight-card:nth-child(2){border-top:3px solid var(--purple)}.insight-card:nth-child(3){border-top:3px solid var(--cyan)}.insight-card:nth-child(4){border-top:3px solid var(--green)}.pace-card{display:flex;flex-wrap:wrap;gap:10px 24px;margin-top:12px;padding:11px 14px;border:1px solid #c9d8e8;border-radius:10px;background:#f5f8fb;color:var(--muted);font-size:.78rem}.pace-card b{color:var(--ink);margin-right:5px}.runway-strip{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:0;padding:0;overflow:hidden}.runway-item{min-width:0;padding:10px 12px;border-right:1px solid #d9e2ec}.runway-item:last-child{border-right:0}.runway-item span,.runway-item b,.runway-item small{display:block}.runway-item span{font-size:.62rem;font-weight:800;letter-spacing:.045em;text-transform:uppercase}.runway-item b{margin:3px 0 2px;font-size:.9rem;line-height:1.2}.runway-item small{font-size:.66rem;line-height:1.25}.trajectory-chart{display:block;width:100%;height:auto;margin-top:8px}.chart-grid{stroke:#dfe7ef;stroke-width:1}.axis-label,.axis-caption,.mini-title{fill:#6b7c93;font-size:11px}.mini-title{font-weight:800;letter-spacing:.08em}.actual-line,.attributed-line{fill:none;stroke-width:4;stroke-linejoin:round;stroke-linecap:round}.actual-line{stroke:var(--purple)}.attributed-line{stroke:var(--cyan)}.actual-projection,.attributed-projection{stroke-width:3;stroke-dasharray:8 7}.actual-projection{stroke:var(--purple)}.attributed-projection{stroke:var(--cyan)}.cutoff-line{stroke:#94a3b8;stroke-width:1.5;stroke-dasharray:3 5}.actual-dot{fill:var(--purple)}.attributed-dot{fill:var(--cyan)}.daily-actual{fill:#9c87e8}.daily-attributed{fill:#1cb7c5}.mini-axis{stroke:#9fb3c8}.model-table,.hierarchy-table{width:100%;border-collapse:collapse;margin-top:14px}.model-table th,.model-table td,.hierarchy-table th,.hierarchy-table td{padding:11px 10px;border-bottom:1px solid #e6edf4;text-align:right;vertical-align:middle;font-size:.79rem}.model-table th,.hierarchy-table th{color:#52667a;background:#f5f8fb;text-transform:uppercase;letter-spacing:.045em;font-size:.68rem}.model-table th:first-child,.model-table td:first-child,.hierarchy-table th:first-child,.hierarchy-table td:first-child{text-align:left}.model-table td:first-child b,.model-table td:first-child small,.hierarchy-table td:first-child b,.hierarchy-table td:first-child code,.hierarchy-table td:first-child small,.hierarchy-table td small{display:block}.model-table small,.hierarchy-table small{margin-top:3px;color:var(--muted);font-size:.66rem;line-height:1.25}.model-rank{display:inline-flex;width:22px;height:22px;margin-right:8px;align-items:center;justify-content:center;border-radius:6px;background:#e0edff;color:#1756a9;font-weight:800}.matrix-bar{height:5px;margin-top:5px;border-radius:99px;background:#e6edf4;overflow:hidden}.matrix-bar span{display:block;height:100%;background:var(--blue)}.heat-note{display:flex;align-items:center;gap:12px;margin:10px 0 16px;padding:12px 14px;border-radius:11px;background:#eaf4ff;color:#173f70}.heat-note b{white-space:nowrap}.heatmap{display:grid;grid-template-columns:54px repeat(13,minmax(52px,1fr));gap:5px;align-items:stretch}.heat-heading,.heat-day{display:flex;align-items:center;justify-content:center;color:var(--muted);font-weight:700;font-size:.66rem}.heat-day{justify-content:flex-start;padding-left:7px;border-left:3px solid transparent}.heat-day.workday{border-left-color:var(--blue)}.heat-cell{min-height:59px;display:flex;flex-direction:column;justify-content:center;align-items:center;border:1px solid rgba(16,42,67,.08);border-radius:8px;color:#17324d}.heat-cell.light{color:#fff}.heat-cell span{font-size:.73rem;font-weight:800}.heat-cell small{margin-top:3px;font-size:.57rem;opacity:.78}.heat-insights{display:grid;grid-template-columns:repeat(3,1fr);gap:11px;margin-top:15px}.heat-insights article{padding:13px;border-radius:11px;background:#f5f8fb;border:1px solid #e1e9f0}.heat-insights span,.heat-insights b,.heat-insights strong,.heat-insights small{display:block}.heat-insights span{color:var(--muted);font-size:.65rem;text-transform:uppercase;letter-spacing:.05em}.heat-insights b{margin-top:5px;font-size:.8rem}.heat-insights strong{margin-top:4px;color:var(--blue)}.heat-insights small{margin-top:5px;color:var(--muted);font-size:.68rem}.hierarchy-wrap{overflow-x:auto}.hierarchy-table{min-width:1120px}.group-row{background:#eaf2fb}.group-row td{border-top:2px solid #aac4de;font-weight:700}.caller-row td:first-child{padding-left:28px;border-left:4px solid #d6e4f0}.caller-row code{overflow-wrap:anywhere;color:#4f6378;font-size:.67rem}.progress{height:6px;min-width:90px;margin-top:5px;overflow:hidden;border-radius:99px;background:#dfe7ef}.progress span{display:block;height:100%;background:var(--green)}.progress.warning span{background:var(--amber)}.progress.danger span{background:var(--red)}.nonadditive{padding:13px 15px;border:1px solid #f4cc8b;border-radius:10px;background:#fff8e8;color:#70430a;line-height:1.45}.definitions{display:grid;grid-template-columns:repeat(3,1fr);gap:12px}.definition{padding:15px;border:1px solid var(--line);border-radius:12px}.definition b{display:block;margin-bottom:6px}.definition p{margin:0;color:var(--muted);font-size:.8rem;line-height:1.45}.provenance-grid{display:grid;grid-template-columns:1fr 1fr;gap:14px}.provenance pre{max-height:320px;overflow:auto;margin:8px 0 0;padding:12px;border-radius:9px;background:#0d2038;color:#d7e9fb;font:11px/1.45 Consolas,monospace;white-space:pre-wrap;overflow-wrap:anywhere}.footer{padding:22px 42px;background:#0b1f38;color:#bdd2e7;font-size:.72rem;line-height:1.5}.footer strong{color:#fff}@media(max-width:980px){.kpis{grid-template-columns:repeat(2,1fr)}.summary-grid{grid-template-columns:1fr}.donuts{grid-template-columns:repeat(2,minmax(0,1fr));grid-template-rows:auto}.heatmap{overflow-x:auto;grid-template-columns:50px repeat(13,58px)}.heat-insights,.definitions,.provenance-grid{grid-template-columns:1fr}.classification{position:static;align-items:flex-start;flex-direction:column}.content{padding:28px 22px}.hero{padding:42px 24px}.hero h1{font-size:2.1rem}}@media(max-width:680px){.donuts{grid-template-columns:1fr}.donut-card{grid-template-columns:132px minmax(0,1fr);min-height:158px}.donut{width:136px}}@page{size:Letter landscape;margin:.35in} @media print{html{width:100%;background:#fff;color:#102a43;font-family:"Segoe UI",Arial,sans-serif;font-size:8pt;line-height:1.25}body{width:100%;margin:0;background:#fff}.report{width:100%;max-width:none;margin:0;box-shadow:none;background:#fff}.classification{position:static}.hero,.classification,.kpi,.donut-card,.top-ten-card,.chart-card,.heat-card,.definition,.provenance,.section-head,.pace-card,.insight-ribbon,.insight-card{break-inside:avoid;page-break-inside:avoid}.section,.table-card{break-inside:auto;page-break-inside:auto}.hero,.classification,.kpi,.donut-card,.top-ten-card,.chart-card,.heat-card,.definition,.provenance,.badge,.progress,.top-bar,.heat-cell,.insight-card{-webkit-print-color-adjust:exact;print-color-adjust:exact}.content{padding:.2in .16in}.insight-ribbon{gap:5pt;margin-bottom:6pt}.insight-card{padding:6pt 7pt;border-radius:8px}.insight-card span{font-size:5.8pt}.insight-card b{margin:2pt 0;font-size:11.5pt}.insight-card small{font-size:5.7pt;line-height:1.18}.runway-strip{margin-top:6pt;font-size:6pt}.runway-item{padding:6pt 7pt}.runway-item span{font-size:5.5pt}.runway-item b{font-size:7pt}.runway-item small{font-size:5.4pt;line-height:1.15}.section{margin-top:.14in}.section-head{margin-bottom:.08in}.top-ten-card,.chart-card,.heat-card,.table-card,.provenance{box-shadow:none}.table-card{width:100%;overflow:visible}.model-table,.hierarchy-table{width:100%;min-width:0;max-width:100%;table-layout:fixed;border-spacing:0;border-collapse:collapse}.model-table thead,.hierarchy-table thead{display:table-header-group}.model-table tfoot,.hierarchy-table tfoot{display:table-footer-group}.model-table tr,.hierarchy-table tr{break-inside:avoid;page-break-inside:avoid}.model-table th,.model-table td,.hierarchy-table th,.hierarchy-table td{max-width:0;padding:3.5pt 4pt;overflow-wrap:anywhere;word-break:normal;white-space:normal;hyphens:auto;line-height:1.18}.model-table th,.model-table td{font-size:7pt}.hierarchy-table th{font-size:6.15pt;letter-spacing:.015em}.hierarchy-table td{font-size:6.65pt}.hierarchy-table code,.hierarchy-table small,.model-table small{overflow-wrap:anywhere;word-break:normal;white-space:normal}.hierarchy-table .progress{margin-top:2pt;height:5px}.footer{break-before:auto;font-size:6.5pt}a{text-decoration:none;color:inherit}}
</style>
</head>
<body>
<main class="report" data-report="apim-executive" data-schema-version="${bundle.schemaVersion}" data-reporting-month="${escapeHtml(metadata.reportingMonth)}" data-distinct-callers="${model.distinctCallers.length}" data-group-memberships="${model.hierarchy.reduce((sum, group) => sum + group.distinctCallerCount, 0)}">
  <div class="classification" role="note"><strong>INTERNAL CONFIDENTIAL · ACCESS RESTRICTED</strong><span>${escapeHtml(metadata.classificationNotice)} Full source-provided caller names and stable caller IDs are intentionally retained; handle only in approved controlled locations.</span></div>
  <header class="hero">
    <p class="eyebrow">APIM · Executive usage and cost accountability</p>
    <h1>${escapeHtml(metadata.reportTitle)}</h1>
    <div class="hero-meta"><span>${escapeHtml(month)}</span><span>UTC interval: ${escapeHtml(metadata.fromUtc)} to ${escapeHtml(metadata.untilUtcExclusive)} (exclusive)</span><span>Generated ${escapeHtml(formatUtc(metadata.generatedAtUtc))}</span><span>Demand time zone: ${escapeHtml(metadata.localTimeZone)}</span></div>
  </header>
  <div class="content">
    <section class="section" aria-labelledby="executive-overview">
      <div class="section-head"><div><h2 id="executive-overview">Executive overview</h2><p>Three deliberately separate financial views prevent reference pricing from being mistaken for authoritative spend.</p></div><span class="badge">${model.distinctCallers.length} DISTINCT STABLE CALLERS</span></div>
      <div class="kpis">
        <article class="kpi" data-kpi="cost-management-actual" data-value-usd="${machineNumber(totals.actualCostUsd)}"><span>Cost Management actual</span><b>${money(totals.actualCostUsd)}</b><small>Authoritative resource-level ActualCost for the supplied interval.</small></article>
        <article class="kpi" data-kpi="attributed-actual" data-value-usd="${machineNumber(totals.attributedActualUsd)}"><span>Attributed actual</span><b>${money(totals.attributedActualUsd)}</b><small>${totals.reconciliationPercent === null ? 'Proportional caller attribution unavailable for the supplied evidence.' : `Proportional caller attribution; ${number(totals.reconciliationPercent, 2)}% of Cost Management actual.`}</small></article>
        <article class="kpi" data-kpi="reference-diagnostic" data-value-usd="${machineNumber(totals.referenceDiagnosticUsd)}"><span>Reference diagnostic</span><b>${money(totals.referenceDiagnosticUsd)}</b><small>Reference-equivalent model-rate diagnostic; not actual or invoice spend.</small></article>
        <article class="kpi" data-kpi="distinct-caller-target" data-value-usd="${machineNumber(totals.distinctCallerTargetUsd)}"><span>Distinct-caller target</span><b>${money(totals.distinctCallerTargetUsd)}</b><small>${model.distinctCallers.length} stable CallerId values counted once at their own supplied targets.</small></article>
      </div>
    </section>

    <section class="section" aria-labelledby="allocation-summary">
      <div class="section-head"><div><h2 id="allocation-summary">Allocation and target posture</h2><p>Donuts use separate denominators. Top-ten bars aggregate each stable CallerId across every group before comparing attributed actual with that caller's own target.</p></div><span class="badge warning">IDENTITY-LEVEL TARGETS</span></div>
      <div class="summary-grid">
        <div class="donuts">
          ${renderDonut({ id: 'RECONCILED', title: 'Attributed actual / Cost Management actual', numerator: totals.attributedActualUsd, denominator: totals.actualCostUsd, numeratorLabel: 'attributed actual', denominatorLabel: 'Cost Management actual', color: '#6941c6' })}
          ${renderDonut({ id: 'TARGET', title: 'Attributed actual / distinct-caller target', numerator: totals.attributedActualUsd, denominator: totals.distinctCallerTargetUsd, numeratorLabel: 'attributed actual', denominatorLabel: 'distinct-caller target', color: '#0b69d1' })}
        </div>
        <article class="top-ten-card"><h3>Top ten distinct callers by attributed actual</h3><p class="muted">Stable CallerId aggregation across groups · bar width is attributed actual ÷ caller's own target.</p><div class="top-list">${topTen}</div></article>
      </div>
    </section>

    <section class="section" aria-labelledby="monthly-trajectory">
      <div class="section-head"><div><h2 id="monthly-trajectory">Monthly actual vs attributed trajectory</h2><p>Cumulative Cost Management actual and attributed actual, with paired daily bars for the observed UTC interval.</p></div><span class="badge">UTC DAILY GRAIN</span></div>
      <article class="chart-card" data-trajectory-summary="true" data-actual-total-usd="${machineNumber(model.trajectory.actualTotalUsd)}" data-attributed-total-usd="${machineNumber(model.trajectory.attributedTotalUsd)}" data-attributed-partial="${escapeHtml(attributedPartial)}" data-attributed-evidence-state="${escapeHtml(model.trajectory.attributedEvidenceState)}" data-projected-actual-usd="${machineNumber(model.trajectory.projectedActualUsd)}" data-projected-attributed-usd="${machineNumber(model.trajectory.projectedAttributedUsd)}" data-projected-attributed-partial="${escapeHtml(attributedPartial)}" data-elapsed-days="${machineNumber(model.trajectory.elapsedDays)}" data-month-days="${model.trajectory.daysInMonth}" data-projection-kind="directional-not-forecast">
        <div class="legend"><span><i class="actual"></i>Cost Management actual</span><span><i class="attributed"></i>Attributed actual</span><span><i class="projection"></i>Straight-line run-rate extension</span></div>
        <p class="directional"><strong>Directional run-rate · not a forecast.</strong> The straight-line extension divides each MTD total by ${number(model.trajectory.elapsedDays, 3)} elapsed UTC days and scales it to ${model.trajectory.daysInMonth} calendar days; it does not model demand, price, seasonality, commitments, or future usage.${projectionQualification}</p>
        <div class="insight-ribbon" aria-label="Source-backed monthly utilization insights">
          <article class="insight-card" data-insight="projected-attributed-landing" data-value-usd="${machineAttribute(model.insights.projectedAttributedUsd)}" data-percent="${machineAttribute(projectedPacePercent)}" data-partial-evidence="${escapeHtml(attributedPartial)}" data-evidence-state="${escapeHtml(model.trajectory.attributedEvidenceState)}" data-value-kind="directional-not-forecast"><span>Projected attributed landing</span><b>${money(model.insights.projectedAttributedUsd)}</b><small>${projectedPacePercent === null ? 'Not available' : `${number(projectedPacePercent, 2)}% of distinct-caller target`} · ${projectionDirection}</small></article>
          <article class="insight-card" data-insight="cost-management-attribution-alignment" data-value-percent="${machineAttribute(model.insights.costAttributionAlignmentPercent)}" data-unattributed-usd="${machineAttribute(model.insights.unattributedActualUsd)}"><span>Cost Management attribution alignment</span><b>${model.insights.costAttributionAlignmentPercent === null ? 'Not available' : `${number(model.insights.costAttributionAlignmentPercent, 2)}%`}</b><small>${model.insights.unattributedActualUsd === null ? 'Attribution unavailable; resource-level difference cannot be calculated' : `${money(model.insights.unattributedActualUsd)} remains resource-level actual outside caller attribution`}</small></article>
          <article class="insight-card" data-insight="leading-model-concentration" data-model="${leadingModel ? escapeHtml(leadingModel.model) : ''}" data-value-percent="${machineAttribute(leadingModel ? leadingModel.attributedSharePercent : null)}" data-attributed-usd="${machineAttribute(leadingModel ? leadingModel.attributedActualUsd : null)}"><span>Leading model concentration</span><b>${leadingModel && leadingModel.attributedSharePercent !== null ? `${number(leadingModel.attributedSharePercent, 2)}%` : 'Not available'}</b><small>${leadingModel ? escapeHtml(leadingModel.model) : 'No model'} · share of attributed actual, not token or reference volume</small></article>
          <article class="insight-card" data-insight="weekday-business-hours-token-share" data-value-percent="${machineAttribute(model.insights.weekdayBusinessHoursPercent)}" data-tokens="${model.insights.weekdayBusinessHoursTokens}" data-total-tokens="${model.heatmap.totalTokens}" data-window-start-hour="8" data-window-end-hour="17"><span>Weekday 08:00–17:59 token share</span><b>${model.insights.weekdayBusinessHoursPercent === null ? 'Not available' : `${number(model.insights.weekdayBusinessHoursPercent, 2)}%`}</b><small>${compactTokens(model.insights.weekdayBusinessHoursTokens)} of ${compactTokens(model.heatmap.totalTokens)} source tokens · weekdays in ${escapeHtml(metadata.localTimeZone)}</small></article>
        </div>
        <div class="pace-card runway-strip" data-current-percent="${machineAttribute(currentPacePercent)}" data-projected-percent="${machineAttribute(projectedPacePercent)}" data-target-usd="${machineAttribute(totals.distinctCallerTargetUsd)}" data-elapsed-days="${machineAttribute(model.trajectory.elapsedDays)}" data-month-days="${model.trajectory.daysInMonth}" data-elapsed-percent="${machineAttribute(model.insights.elapsedMonthPercent)}">
          <article class="runway-item" data-pace="distinct-caller-target" data-current-percent="${machineAttribute(currentPacePercent)}" data-projected-percent="${machineAttribute(projectedPacePercent)}" data-target-usd="${machineAttribute(totals.distinctCallerTargetUsd)}" data-partial-evidence="${escapeHtml(attributedPartial)}" data-evidence-state="${escapeHtml(model.trajectory.attributedEvidenceState)}"><span>Distinct-caller target runway</span><b>${currentPacePercent === null ? 'Not available' : `${number(currentPacePercent, 2)}% now`} · ${projectedPacePercent === null ? 'Not available' : `${number(projectedPacePercent, 2)}% projected`}</b><small>${money(totals.distinctCallerTargetUsd)} target · ${attributedPartial ? 'partial-evidence projection is directional, not forecast' : 'projection is directional, not forecast'}</small></article>
          <article class="runway-item" data-pace="peak-attributed-day" data-day-utc="${peakAttributedDay ? escapeHtml(peakAttributedDay.dayUtc) : ''}" data-value-usd="${machineAttribute(peakAttributedDay ? peakAttributedDay.valueUsd : null)}"><span>Peak attributed day</span><b>${money(peakAttributedDay ? peakAttributedDay.valueUsd : null)}</b><small>${peakAttributedDay ? escapeHtml(peakAttributedDay.dayUtc) : 'Not available'} · UTC attributed actual</small></article>
          <article class="runway-item" data-pace="peak-cost-management-day" data-day-utc="${peakActualDay ? escapeHtml(peakActualDay.dayUtc) : ''}" data-value-usd="${machineAttribute(peakActualDay ? peakActualDay.valueUsd : null)}"><span>Peak Cost Management day</span><b>${money(peakActualDay ? peakActualDay.valueUsd : null)}</b><small>${peakActualDay ? escapeHtml(peakActualDay.dayUtc) : 'Not available'} · source UsageDate</small></article>
          <article class="runway-item" data-pace="elapsed-month" data-elapsed-days="${machineAttribute(model.trajectory.elapsedDays)}" data-month-days="${model.trajectory.daysInMonth}" data-value-percent="${machineAttribute(model.insights.elapsedMonthPercent)}"><span>Month elapsed</span><b>${number(model.insights.elapsedMonthPercent, 2)}%</b><small>${number(model.trajectory.elapsedDays, 3)} of ${model.trajectory.daysInMonth} UTC calendar days</small></article>
        </div>
        ${trajectory}
      </article>
    </section>

    <section class="section" aria-labelledby="model-portfolio">
      <div class="section-head"><div><h2 id="model-portfolio">Model portfolio</h2><p>Daily/model evidence aggregated across the observed UTC interval. Reference diagnostic remains separate from attributed actual.</p></div><span class="badge">${model.modelPortfolio.length} MODELS</span></div>
      <article class="table-card"><table class="model-table"><colgroup><col style="width:35%"><col style="width:13%"><col style="width:16%"><col style="width:14%"><col style="width:11%"><col style="width:11%"></colgroup><thead><tr><th>Model</th><th>Total tokens</th><th>Reference diagnostic</th><th>Attributed actual</th><th>Attributed share</th><th>Active UTC days</th></tr></thead><tbody>${modelRows}</tbody></table></article>
    </section>

    <section class="section" aria-labelledby="demand-pattern">
      <div class="section-head"><div><h2 id="demand-pattern">Weekday / hour demand pattern</h2><p>Prompt-plus-completion token demand in ${escapeHtml(metadata.localTimeZone)}. This is token volume, not request count, cost, concurrency, or latency.</p></div><span class="badge">07:00–19:59 LOCAL</span></div>
      <article class="heat-card" data-heatmap="weekday-hour" data-aggregation="mtd-totals-not-averages" data-local-time-zone="${escapeHtml(metadata.localTimeZone)}" data-cell-count="${model.heatmap.cells.length}">
        <div class="heat-note"><b>MTD TOTALS · NOT AVERAGES</b><span>Each cell combines every matching weekday/hour block in the supplied reporting interval; it is not an average. For example, a Tuesday 2 PM cell is the cumulative sum of every Tuesday 2:00–2:59 PM block.</span></div>
        ${heatmap}
      </article>
    </section>

    <section class="section" aria-labelledby="caller-hierarchy">
      <div class="section-head"><div><h2 id="caller-hierarchy">Group and caller hierarchy</h2><p>Group rows are followed by full source-provided caller identities. Caller progress uses the stable identity's attributed actual across groups against that caller's own target.</p></div><span class="badge">${completeCallerRows}/${bundle.callerAttribution.length} ROWS COMPLETE</span></div>
      <p class="nonadditive"><strong>Group membership targets are non-additive.</strong> A stable CallerId can appear in more than one group. Group membership targets total ${money(totals.membershipTargetUsd)}, while the authoritative distinct-caller target is ${money(totals.distinctCallerTargetUsd)} because each stable CallerId is counted once globally.</p>
      <article class="table-card hierarchy-wrap"><table class="hierarchy-table"><colgroup><col style="width:29%"><col style="width:5.5%"><col style="width:9%"><col style="width:11%"><col style="width:10.5%"><col style="width:10.5%"><col style="width:14.5%"><col style="width:10%"></colgroup><thead><tr><th>Group / caller identity</th><th>Callers</th><th>Total tokens</th><th>Reference diagnostic</th><th>Attributed actual</th><th>Target</th><th>Own-target progress</th><th>Coverage</th></tr></thead><tbody>${hierarchyRows}</tbody></table></article>
    </section>

    <section class="section" aria-labelledby="definitions">
      <div class="section-head"><div><h2 id="definitions">Definitions and evidence boundary</h2><p>Interpretation rules used throughout this controlled report.</p></div></div>
      <div class="definitions">
        <article class="definition"><b>Cost Management actual</b><p>Authoritative resource-level PreTaxCost from ActualCost evidence for the supplied interval.</p></article>
        <article class="definition"><b>Attributed actual</b><p>Proportional allocation derived from reviewed model allocation factors. It is reconciliation evidence, not invoice-exact caller billing.</p></article>
        <article class="definition"><b>Reference diagnostic</b><p>Reference-equivalent model-rate calculation used for diagnostics. It is not Cost Management actual, attributed actual, a quote, or an invoice.</p></article>
      </div>
      <article class="provenance"><div class="provenance-grid"><div><h3>Reviewed rate snapshot metadata</h3><pre>${prettyMetadata(metadata.rateSnapshot)}</pre></div><div><h3>Source metadata</h3><pre>${prettyMetadata(metadata.sources)}</pre></div></div></article>
    </section>
  </div>
  <footer class="footer"><strong>INTERNAL CONFIDENTIAL · ACCESS RESTRICTED.</strong> ${escapeHtml(metadata.classificationNotice)} Reporting interval ${escapeHtml(metadata.fromUtc)} through ${escapeHtml(metadata.untilUtcExclusive)} exclusive. Generated ${escapeHtml(metadata.generatedAtUtc)}.</footer>
</main>
</body>
</html>\n`;
}

function isPathWithin(candidate, root) {
  const relative = path.relative(root, candidate);
  if (relative === '') return true;
  return !relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative);
}

function assertSafeInputPath(inputPath, repositoryRoot = path.resolve(__dirname, '..')) {
  if (typeof inputPath !== 'string' || inputPath.trim() !== inputPath || inputPath.length === 0) {
    throw new Error('Input path must be a non-empty path without surrounding whitespace.');
  }
  const requested = path.resolve(inputPath);
  let stat;
  try {
    stat = fs.statSync(requested);
  } catch {
    throw new Error('Input bundle must already exist.');
  }
  if (!stat.isFile()) throw new Error('Input bundle must be a regular file.');
  const requestedReal = fs.realpathSync(requested);
  const repositoryResolved = path.resolve(repositoryRoot);
  const repositoryReal = fs.realpathSync(repositoryRoot);
  const normalize = value => process.platform === 'win32' ? value.toLowerCase() : value;
  if (isPathWithin(normalize(requested), normalize(repositoryResolved)) ||
      isPathWithin(normalize(requestedReal), normalize(repositoryReal))) {
    throw new Error('Prepared executive-report input bundles must be outside the repository.');
  }
  return requestedReal;
}

function assertSafeOutputPath(outputPath, repositoryRoot = path.resolve(__dirname, '..')) {
  if (typeof outputPath !== 'string' || outputPath.trim() !== outputPath || outputPath.length === 0) {
    throw new Error('Output path must be a non-empty path without surrounding whitespace.');
  }
  const requested = path.resolve(outputPath);
  if (path.extname(requested).toLowerCase() !== '.html') throw new Error('Output path must use the .html extension.');
  const parent = path.dirname(requested);
  let parentStat;
  try {
    parentStat = fs.statSync(parent);
  } catch {
    throw new Error('Output parent directory must already exist.');
  }
  if (!parentStat.isDirectory()) throw new Error('Output parent must be a directory.');
  const parentReal = fs.realpathSync(parent);
  const repositoryReal = fs.realpathSync(repositoryRoot);
  const candidate = path.join(parentReal, path.basename(requested));
  const normalizedCandidate = process.platform === 'win32' ? candidate.toLowerCase() : candidate;
  const normalizedRepository = process.platform === 'win32' ? repositoryReal.toLowerCase() : repositoryReal;
  if (isPathWithin(normalizedCandidate, normalizedRepository)) {
    throw new Error('Executive-report output must be outside the repository.');
  }
  if (fs.existsSync(candidate)) throw new Error('Output file already exists; choose a new filename.');
  return candidate;
}

function writeExclusiveUtf8(outputPath, content) {
  let descriptor;
  let created = false;
  try {
    descriptor = fs.openSync(outputPath, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL, 0o600);
    created = true;
    fs.writeFileSync(descriptor, content, { encoding: 'utf8' });
    fs.fsyncSync(descriptor);
  } catch (error) {
    if (descriptor !== undefined) {
      try { fs.closeSync(descriptor); } catch { /* preserve the original failure */ }
      descriptor = undefined;
    }
    if (created) {
      try { fs.unlinkSync(outputPath); } catch { /* best-effort partial-output cleanup */ }
    }
    if (error && error.code === 'EEXIST') throw new Error('Output file already exists; choose a new filename.');
    throw error;
  } finally {
    if (descriptor !== undefined) fs.closeSync(descriptor);
  }
}

function readBundle(inputPath, repositoryRoot = path.resolve(__dirname, '..')) {
  const resolved = assertSafeInputPath(inputPath, repositoryRoot);
  const stat = fs.statSync(resolved);
  if (!stat.isFile()) throw new Error('Input bundle must be a regular file.');
  if (stat.size > MAX_INPUT_BYTES) throw new Error(`Input bundle exceeds the ${MAX_INPUT_BYTES} byte safety limit.`);
  const text = fs.readFileSync(resolved, 'utf8').replace(/^\uFEFF/u, '');
  let bundle;
  try {
    bundle = JSON.parse(text);
  } catch (error) {
    throw new Error(`Input bundle is not valid JSON: ${error.message}`);
  }
  return bundle;
}

function main(argv = process.argv.slice(2)) {
  if (argv.length !== 2) {
    throw new Error('Usage: node scripts/render-apim-executive-report.js BUNDLE.json OUTPUT.html');
  }
  const [inputPath, requestedOutputPath] = argv;
  const outputPath = assertSafeOutputPath(requestedOutputPath);
  const html = renderHtml(readBundle(inputPath));
  writeExclusiveUtf8(outputPath, html);
  process.stdout.write(`Rendered executive report: ${outputPath}\n`);
}

module.exports = Object.freeze({
  SCHEMA_VERSION,
  HEAT_HOURS,
  validateBundle,
  aggregateDistinctCallers,
  aggregateCallerHierarchy,
  aggregateModelPortfolio,
  buildTrajectory,
  buildHeatmap,
  buildReportModel,
  renderHtml,
  assertSafeInputPath,
  assertSafeOutputPath,
  writeExclusiveUtf8,
  readBundle,
  main
});

if (require.main === module) {
  try {
    main();
  } catch (error) {
    process.stderr.write(`render-apim-executive-report: ${error.message}\n`);
    process.exitCode = 1;
  }
}
