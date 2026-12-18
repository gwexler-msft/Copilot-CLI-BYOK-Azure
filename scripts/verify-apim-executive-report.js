'use strict';

const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const sha256 = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const close = (left, right, tolerance = 1e-6) => Math.abs(left - right) <= tolerance;
const sum = (rows, field) => rows.reduce((total, row) => total + numeric(row[field], field), 0);
const sumNullable = (rows, field) => {
  const values = rows.filter(row => row[field] !== null).map(row => numeric(row[field], field));
  return values.length ? values.reduce((total, value) => total + value, 0) : null;
};
const addNullable = (left, right) => right === null ? left : (left === null ? right : left + right);

function numeric(value, name, {nonnegative = true} = {}) {
  const result = Number(value);
  if (!Number.isFinite(result) || (nonnegative && result < 0)) {
    throw new Error(`${name} must be a finite${nonnegative ? ' nonnegative' : ''} number.`);
  }
  return result;
}

function requiredText(value, name) {
  if (typeof value !== 'string' || !value.trim()) throw new Error(`${name} is required.`);
  return value.trim();
}

function requireArray(bundle, name) {
  if (!Array.isArray(bundle[name])) throw new Error(`${name} must be an array.`);
  return bundle[name];
}

function dayKey(value, name) {
  const match = String(value).match(/^(\d{4})-?(\d{2})-?(\d{2})/);
  if (!match) throw new Error(`${name} must begin with an ISO calendar date.`);
  return `${match[1]}${match[2]}${match[3]}`;
}

function aggregate(bundle) {
  if (bundle.schemaVersion !== 1 || !bundle.metadata) throw new Error('Unsupported executive report bundle schema.');
  const metadata = bundle.metadata;
  requiredText(metadata.reportTitle, 'metadata.reportTitle');
  requiredText(metadata.classificationNotice, 'metadata.classificationNotice');
  const month = requiredText(metadata.reportingMonth, 'metadata.reportingMonth');
  if (!/^\d{4}-(?:0[1-9]|1[0-2])$/.test(month)) throw new Error('metadata.reportingMonth is invalid.');
  const from = new Date(requiredText(metadata.fromUtc, 'metadata.fromUtc'));
  const until = new Date(requiredText(metadata.untilUtcExclusive, 'metadata.untilUtcExclusive'));
  if (!Number.isFinite(from.valueOf()) || !Number.isFinite(until.valueOf()) || until <= from) throw new Error('The report interval is invalid.');
  const [reportYear, reportMonth] = month.split('-').map(Number);
  const expectedStart = new Date(Date.UTC(reportYear, reportMonth - 1, 1));
  const expectedEnd = new Date(Date.UTC(reportYear, reportMonth, 1));
  if (from.valueOf() !== expectedStart.valueOf() || until > expectedEnd) throw new Error('The report interval must stay within metadata.reportingMonth.');
  const defaultTarget = numeric(metadata.monthlyTargetPerCaller, 'metadata.monthlyTargetPerCaller');
  if (defaultTarget === 0) throw new Error('metadata.monthlyTargetPerCaller must be positive.');
  const expectedSources = new Set(['queryBundle', 'callerAttribution', 'groupModelAttribution', 'dailyModelAttribution', 'hourlyDemand', 'costDetailed', 'costDaily']);
  if (!Array.isArray(metadata.sources) || metadata.sources.length !== expectedSources.size ||
      metadata.sources.some(source => !expectedSources.delete(source.name) || typeof source.fileName !== 'string' || !/^[0-9a-f]{64}$/.test(source.sha256)) ||
      expectedSources.size !== 0 || !metadata.rateSnapshot || !/^[0-9a-f]{64}$/.test(metadata.rateSnapshot.sha256)) {
    throw new Error('Report metadata must contain the complete source and reviewed-rate hash set.');
  }

  const callers = requireArray(bundle, 'callerAttribution');
  const groupModels = requireArray(bundle, 'groupModelAttribution');
  const dailyModels = requireArray(bundle, 'dailyModelAttribution');
  const hourly = requireArray(bundle, 'hourlyDemand');
  const costDetailed = requireArray(bundle, 'costDetailed');
  const costDaily = requireArray(bundle, 'costDaily');
  if (!callers.length) throw new Error('callerAttribution must contain at least one row.');

  const identities = new Map();
  const groups = new Map();
  const memberships = new Set();
  for (const row of callers) {
    const callerId = requiredText(row.CallerId, 'CallerId');
    const tier = requiredText(row.Tier, 'Tier');
    const membershipKey = `${tier}\u0000${callerId}`;
    if (memberships.has(membershipKey)) throw new Error(`Duplicate caller membership for ${callerId} in ${tier}.`);
    memberships.add(membershipKey);
    const target = numeric(row.MonthlyUsdTarget ?? defaultTarget, 'MonthlyUsdTarget');
    if (target === 0) throw new Error(`Caller ${callerId} has a zero target.`);
    const allocated = row.AllocatedActualUsd === null ? null : numeric(row.AllocatedActualUsd, 'AllocatedActualUsd');
    const reference = row.ReferenceEquivalentUsd === null ? null : numeric(row.ReferenceEquivalentUsd, 'ReferenceEquivalentUsd');
    const tokens = numeric(row.TotalTokens, 'TotalTokens');
    const identity = identities.get(callerId) || {
      callerId, callerName: '', targets: new Set(), tiers: new Set(), allocated: null,
      reference: null, tokens: 0, rows: 0, completeRows: 0
    };
    if (!identity.callerName && row.CallerName) identity.callerName = String(row.CallerName);
    identity.targets.add(target);
    identity.tiers.add(tier);
    identity.allocated = addNullable(identity.allocated, allocated);
    identity.reference = addNullable(identity.reference, reference);
    identity.tokens += tokens;
    identity.rows += 1;
    if (row.Coverage === 'Allocated actual complete') identity.completeRows += 1;
    identities.set(callerId, identity);

    const group = groups.get(tier) || {tier, callerIds: new Set(), allocated: null, reference: null, tokens: 0, target: 0};
    group.callerIds.add(callerId);
    group.allocated = addNullable(group.allocated, allocated);
    group.reference = addNullable(group.reference, reference);
    group.tokens += tokens;
    group.target += target;
    groups.set(tier, group);
  }
  for (const identity of identities.values()) {
    if (identity.targets.size !== 1) throw new Error(`Caller ${identity.callerId} has conflicting targets across groups.`);
    identity.target = [...identity.targets][0];
    identity.percent = identity.allocated === null ? null : 100 * identity.allocated / identity.target;
    identity.remaining = identity.allocated === null ? null : Math.max(0, identity.target - identity.allocated);
    identity.complete = identity.completeRows === identity.rows;
  }
  for (const group of groups.values()) {
    group.percent = group.allocated === null ? null : 100 * group.allocated / group.target;
    group.remaining = group.allocated === null ? null : Math.max(0, group.target - group.allocated);
  }

  const identityRows = [...identities.values()];
  const globalTarget = identityRows.reduce((total, row) => total + row.target, 0);
  const membershipTarget = callers.reduce((total, row) => total + numeric(row.MonthlyUsdTarget ?? defaultTarget, 'MonthlyUsdTarget'), 0);
  const allocated = sumNullable(identityRows, 'allocated');
  const reference = sumNullable(identityRows, 'reference');
  const actualCost = sum(costDetailed, 'PreTaxCost');
  const dailyCostTotal = sum(costDaily, 'PreTaxCost');
  const modelAllocated = sumNullable(groupModels, 'AllocatedActualUsd');
  const modelReference = sumNullable(groupModels, 'ReferenceEquivalentUsd');
  const timelineAllocated = sumNullable(dailyModels, 'AttributedActualUsd');
  const timelineReference = sumNullable(dailyModels, 'ReferenceEquivalentUsd');
  const timelineTokens = sum(dailyModels, 'TotalTokens');
  const hourlyTokens = sum(hourly, 'TotalTokens');
  const hourlyInvalidValues = sum(hourly, 'InvalidValues');

  const attributedByDay = new Map();
  const attributedCompleteByDay = new Map();
  const attributedRowCountByDay = new Map();
  for (const row of dailyModels) {
    const key = dayKey(row.DayUtc, 'DayUtc');
    if (!attributedCompleteByDay.has(key)) attributedCompleteByDay.set(key, true);
    attributedRowCountByDay.set(key, (attributedRowCountByDay.get(key) || 0) + 1);
    if (row.Coverage !== 'Attributed actual complete') attributedCompleteByDay.set(key, false);
    if (row.AttributedActualUsd === null) {
      attributedCompleteByDay.set(key, false);
      continue;
    }
    attributedByDay.set(key, (attributedByDay.get(key) || 0) + numeric(row.AttributedActualUsd, 'AttributedActualUsd'));
  }
  const costByDay = new Map();
  for (const row of costDaily) {
    const key = dayKey(row.UsageDate, 'UsageDate');
    costByDay.set(key, (costByDay.get(key) || 0) + numeric(row.PreTaxCost, 'PreTaxCost'));
  }

  const modelPortfolio = [...dailyModels.reduce((map, row) => {
    const model = requiredText(row.Model, 'Model');
    const item = map.get(model) || {model, attributed: null, tokens: 0, days: new Set()};
    if (row.AttributedActualUsd !== null) item.attributed = addNullable(item.attributed, numeric(row.AttributedActualUsd, 'AttributedActualUsd'));
    item.tokens += numeric(row.TotalTokens, 'TotalTokens');
    item.days.add(dayKey(row.DayUtc, 'DayUtc'));
    map.set(model, item);
    return map;
  }, new Map()).values()].sort((a, b) => (b.attributed ?? -1) - (a.attributed ?? -1) || b.tokens - a.tokens || a.model.localeCompare(b.model));

  const heat = new Map();
  let weekdayBusinessHoursTokens = 0;
  for (const row of hourly) {
    const day = numeric(row.LocalDayOfWeek, 'LocalDayOfWeek');
    const hour = numeric(row.LocalHour, 'LocalHour');
    if (!Number.isInteger(day) || day < 0 || day > 6 || !Number.isInteger(hour) || hour < 0 || hour > 23) {
      throw new Error('Hourly evidence contains an invalid local day or hour.');
    }
    const key = `${day}-${hour}`;
    const tokens = numeric(row.TotalTokens, 'TotalTokens');
    heat.set(key, (heat.get(key) || 0) + tokens);
    if (day >= 1 && day <= 5 && hour >= 8 && hour <= 17) weekdayBusinessHoursTokens += tokens;
  }

  const monthStart = expectedStart;
  const daysInMonth = new Date(Date.UTC(reportYear, reportMonth, 0)).getUTCDate();
  const elapsedDays = (until - monthStart) / 86400000;
  const observedDailyKeys = [];
  for (let instant = monthStart.valueOf(); instant < until.valueOf(); instant += 86400000) {
    const date = new Date(instant);
    observedDailyKeys.push(`${date.getUTCFullYear()}${String(date.getUTCMonth() + 1).padStart(2, '0')}${String(date.getUTCDate()).padStart(2, '0')}`);
  }
  const attributedPartial = timelineAllocated !== null && observedDailyKeys.some(key =>
    !(attributedRowCountByDay.get(key) > 0) || attributedCompleteByDay.get(key) === false
  );
  const attributedEvidenceState = timelineAllocated === null ? 'unavailable' : (attributedPartial ? 'partial' : 'complete');
  const projectedAttributed = timelineAllocated === null ? null : timelineAllocated / elapsedDays * daysInMonth;
  const currentPercent = allocated === null ? null : 100 * allocated / globalTarget;
  const projectedPercent = projectedAttributed === null ? null : 100 * projectedAttributed / globalTarget;
  const costAlignmentPercent = actualCost > 0 && allocated !== null ? 100 * allocated / actualCost : null;
  const unattributedActual = allocated === null ? null : Math.max(0, actualCost - allocated);
  const leadingModel = modelPortfolio.find(model => model.attributed !== null) || null;
  const leadingModelPercent = timelineAllocated > 0 && leadingModel && leadingModel.attributed !== null ? 100 * leadingModel.attributed / timelineAllocated : null;
  const weekdayBusinessHoursPercent = hourlyTokens > 0 ? 100 * weekdayBusinessHoursTokens / hourlyTokens : null;
  const peakFrom = rows => [...rows].sort((left, right) => right[1] - left[1] || left[0].localeCompare(right[0]))[0];
  const peakAttributedEntry = peakFrom(attributedByDay);
  const peakActualEntry = peakFrom(costByDay);
  const currentCumulativeAttributed = timelineAllocated;
  const isoDay = value => `${value.slice(0, 4)}-${value.slice(4, 6)}-${value.slice(6, 8)}`;
  const topCallers = [...identityRows].sort((a, b) => (b.allocated ?? -1) - (a.allocated ?? -1) || b.tokens - a.tokens || a.callerId.localeCompare(b.callerId)).slice(0, 10);

  return {
    metadata, callers, identities, identityRows, groups, globalTarget, membershipTarget,
    allocated, reference, actualCost, dailyCostTotal, modelAllocated, modelReference,
    timelineAllocated, timelineReference, timelineTokens, hourlyTokens, hourlyInvalidValues,
    attributedByDay, attributedCompleteByDay, attributedRowCountByDay, observedDailyKeys, costByDay, modelPortfolio, heat, elapsedDays, daysInMonth,
    attributedPartial, attributedEvidenceState, projectedAttributed, currentCumulativeAttributed, currentPercent, projectedPercent, topCallers,
    costAlignmentPercent, unattributedActual, leadingModel, leadingModelPercent,
    weekdayBusinessHoursTokens, weekdayBusinessHoursPercent,
    peakAttributedDay: peakAttributedEntry ? { dayUtc: isoDay(peakAttributedEntry[0]), valueUsd: peakAttributedEntry[1] } : null,
    peakActualDay: peakActualEntry ? { dayUtc: isoDay(peakActualEntry[0]), valueUsd: peakActualEntry[1] } : null,
    elapsedMonthPercent: 100 * elapsedDays / daysInMonth
  };
}

function decodeHtml(value) {
  return String(value).replace(/&quot;/g, '"').replace(/&#39;/g, "'")
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
}

function visibleText(html) {
  return decodeHtml(String(html)
    .replace(/<style\b[\s\S]*?<\/style>/gi, ' ')
    .replace(/<script\b[\s\S]*?<\/script>/gi, ' ')
    .replace(/<[^>]+>/g, ' '))
    .replace(/\s+/g, ' ').trim();
}

function tagsWithClass(html, tagName, className) {
  const expression = new RegExp(`<${tagName}\\b[^>]*>`, 'gi');
  return [...html.matchAll(expression)].map(match => {
    const attributes = {};
    for (const attribute of match[0].matchAll(/([:\w-]+)="([^"]*)"/g)) attributes[attribute[1]] = decodeHtml(attribute[2]);
    return attributes;
  }).filter(attributes => String(attributes.class || '').split(/\s+/).includes(className));
}

function articlesWithClass(html, className) {
  const escapedClassName = className.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const expression = new RegExp(`<article\\b(?=[^>]*\\bclass="[^"]*\\b${escapedClassName}\\b[^"]*")([^>]*)>([\\s\\S]*?)<\\/article>`, 'gi');
  return [...html.matchAll(expression)].map(match => {
    const attributes = {};
    for (const attribute of match[1].matchAll(/([:\w-]+)="([^"]*)"/g)) attributes[attribute[1]] = decodeHtml(attribute[2]);
    return {attributes, body: match[2]};
  });
}

function childText(body, tagName) {
  const match = new RegExp(`<${tagName}\\b[^>]*>([\\s\\S]*?)<\\/${tagName}>`, 'i').exec(body);
  if (!match) throw new Error(`Rendered element is missing ${tagName} content.`);
  return visibleText(match[1]);
}

function formatMoney(value) {
  if (value === null || !Number.isFinite(value)) return 'Not available';
  return new Intl.NumberFormat('en-US', {style: 'currency', currency: 'USD', minimumFractionDigits: 2, maximumFractionDigits: 2}).format(value);
}

function formatNumber(value, maximumFractionDigits = 0) {
  if (value === null || !Number.isFinite(value)) return 'Not available';
  return new Intl.NumberFormat('en-US', {maximumFractionDigits}).format(value);
}

function formatTokens(value) {
  if (value >= 1_000_000_000) return `${formatNumber(value / 1_000_000_000, 1)}B`;
  if (value >= 1_000_000) return `${formatNumber(value / 1_000_000, 1)}M`;
  if (value >= 1_000) return `${formatNumber(value / 1_000, 1)}K`;
  return formatNumber(value);
}

function renderedNumber(attributes, name) {
  if (!(name in attributes)) throw new Error(`Rendered element is missing ${name}.`);
  return numeric(attributes[name], name, {nonnegative: false});
}

function renderedNullableNumber(attributes, name) {
  if (!(name in attributes)) throw new Error(`Rendered element is missing ${name}.`);
  return attributes[name] === '' ? null : numeric(attributes[name], name, {nonnegative: false});
}

function nullableClose(left, right, tolerance = 1e-6) {
  return left === null || right === null ? left === right : close(left, right, tolerance);
}

function verify(bundle, html) {
  const data = aggregate(bundle);
  const callerRows = tagsWithClass(html, 'tr', 'caller-row');
  const groupRows = tagsWithClass(html, 'tr', 'group-row');
  const topRows = tagsWithClass(html, '(?:div|tr)', 'top-caller');
  const charts = tagsWithClass(html, 'svg', 'trajectory-chart');
  const pace = tagsWithClass(html, '(?:div|section)', 'pace-card');
  const insightCards = tagsWithClass(html, 'article', 'insight-card');
  const visibleInsightCards = articlesWithClass(html, 'insight-card');
  const runwayItems = tagsWithClass(html, 'article', 'runway-item');
  const visibleRunwayItems = articlesWithClass(html, 'runway-item');
  const modelRows = tagsWithClass(html, 'tr', 'model-row');
  const kpiCards = tagsWithClass(html, 'article', 'kpi');
  const visibleKpiCards = articlesWithClass(html, 'kpi');
  const heatCells = tagsWithClass(html, 'div', 'heat-cell');
  const dailyPoints = tagsWithClass(html, 'g', 'daily-point');
  const attributedProjectionLines = tagsWithClass(html, 'line', 'attributed-projection');
  const actualPaths = tagsWithClass(html, 'path', 'actual-line');
  const attributedPaths = tagsWithClass(html, 'path', 'attributed-line');
  const actualProjectionLines = tagsWithClass(html, 'line', 'actual-projection');
  const cutoffLines = tagsWithClass(html, 'line', 'cutoff-line');
  const actualDots = tagsWithClass(html, 'circle', 'actual-dot');
  const attributedDots = tagsWithClass(html, 'circle', 'attributed-dot');
  const attributedDailyBars = tagsWithClass(html, 'rect', 'daily-attributed');
  const actualDailyBars = tagsWithClass(html, 'rect', 'daily-actual');
  const dailyBarClips = tagsWithClass(html, 'clipPath', 'daily-bars-cutoff-clip');
  const projectionDirection = data.attributedPartial
    ? 'directional from partial evidence; missing values are excluded, not zero-filled; not a forecast'
    : 'straight-line directional; not a forecast';
  const pathEndpoint = attributes => {
    const points = [...String(attributes.d || '').matchAll(/[ML](-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)/g)];
    return points.length ? {x: numeric(points.at(-1)[1], 'path endpoint x', {nonnegative: false}), y: numeric(points.at(-1)[2], 'path endpoint y', {nonnegative: false})} : null;
  };

  const checks = {};
  checks.distinctCallerAggregation = nullableClose(sumNullable(data.identityRows, 'allocated'), data.allocated);
  checks.nonAdditiveMembershipAccounting = data.membershipTarget >= data.globalTarget &&
    close(data.membershipTarget - data.globalTarget, [...data.identities.values()].reduce((total, row) => total + (row.tiers.size - 1) * row.target, 0));
  checks.groupModelAllocatedReconciles = nullableClose(data.modelAllocated, data.allocated, 0.001);
  checks.groupModelReferenceReconciles = nullableClose(data.modelReference, data.reference, 0.001);
  checks.dailyAttributedReconciles = nullableClose(data.timelineAllocated, data.allocated, 0.001);
  checks.dailyReferenceReconciles = nullableClose(data.timelineReference, data.reference, 0.001);
  checks.dailyCostReconciles = close(data.dailyCostTotal, data.actualCost, 0.000001);
  checks.hourlyTokensReconcile = close(data.hourlyTokens, data.timelineTokens, 0.5);
  checks.hourlyValuesValid = data.hourlyInvalidValues === 0;

  checks.renderedCallersMatch = callerRows.length === data.callers.length && callerRows.every(row => {
    const source = data.identities.get(row['data-caller-id']);
    return source && nullableClose(renderedNullableNumber(row, 'data-actual'), source.allocated, 0.00005) &&
      close(renderedNumber(row, 'data-target'), source.target, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-percent'), source.percent, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-remaining'), source.remaining, 0.00005);
  });
  checks.renderedGroupsMatch = groupRows.length === data.groups.size && groupRows.every(row => {
    const source = data.groups.get(row['data-group']);
    return source && nullableClose(renderedNullableNumber(row, 'data-actual'), source.allocated, 0.00005) &&
      close(renderedNumber(row, 'data-target'), source.target, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-percent'), source.percent, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-remaining'), source.remaining, 0.00005);
  });
  checks.topTenUsesDistinctCallers = topRows.length === data.topCallers.length && topRows.every((row, index) => {
    const source = data.topCallers[index];
    return row['data-caller-id'] === source.callerId && nullableClose(renderedNullableNumber(row, 'data-actual'), source.allocated, 0.00005) &&
      close(renderedNumber(row, 'data-target'), source.target, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-percent'), source.percent, 0.00005);
  });
  const kpiByName = new Map(kpiCards.map(row => [row['data-kpi'], row]));
  const visibleKpiByName = new Map(visibleKpiCards.map(row => [row.attributes['data-kpi'], row]));
  const kpiExpectations = new Map([
    ['cost-management-actual', {value: data.actualCost, visible: formatMoney(data.actualCost), qualification: 'Authoritative resource-level ActualCost for the supplied interval.'}],
    ['attributed-actual', {value: data.allocated, visible: formatMoney(data.allocated), qualification: data.costAlignmentPercent === null ? 'Proportional caller attribution unavailable for the supplied evidence.' : `Proportional caller attribution; ${formatNumber(data.costAlignmentPercent, 2)}% of Cost Management actual.`}],
    ['reference-diagnostic', {value: data.reference, visible: formatMoney(data.reference), qualification: 'Reference-equivalent model-rate diagnostic; not actual or invoice spend.'}],
    ['distinct-caller-target', {value: data.globalTarget, visible: formatMoney(data.globalTarget), qualification: `${data.identities.size} stable CallerId values counted once at their own supplied targets.`}]
  ]);
  checks.executiveKpiValuesMatch = kpiCards.length === 4 && visibleKpiCards.length === 4 &&
    [...kpiExpectations].every(([name, expected]) => {
      const attributes = kpiByName.get(name);
      const visible = visibleKpiByName.get(name);
      return attributes && visible && nullableClose(renderedNullableNumber(attributes, 'data-value-usd'), expected.value, 0.00005) &&
        childText(visible.body, 'b') === expected.visible && childText(visible.body, 'small') === expected.qualification;
    });
  const currentAttributedIncomplete = data.observedDailyKeys.some(key =>
    !(data.attributedRowCountByDay.get(key) > 0) || data.attributedCompleteByDay.get(key) === false
  );
  const chartLeft = 76;
  const chartWidth = 1120 - chartLeft - 42;
  const expectedCutoffX = chartLeft + (data.elapsedDays / data.daysInMonth) * chartWidth;
  const expectedMonthEndX = 1120 - 42;
  const actualPathEnd = actualPaths.length === 1 ? pathEndpoint(actualPaths[0]) : null;
  const attributedPathEnd = attributedPaths.length === 1 ? pathEndpoint(attributedPaths[0]) : null;
  checks.trajectoryAndProjectionMatch = charts.length === 1 && pace.length === 1 &&
    actualProjectionLines.length === 1 && cutoffLines.length === 1 && actualDots.length === 1 && actualPathEnd &&
    close(actualPathEnd.x, expectedCutoffX, 0.01) && close(actualPathEnd.x, renderedNumber(actualDots[0], 'cx'), 0.01) &&
    close(actualPathEnd.x, renderedNumber(actualProjectionLines[0], 'x1'), 0.01) &&
    close(renderedNumber(actualProjectionLines[0], 'x1'), expectedCutoffX, 0.00005) &&
    close(renderedNumber(actualProjectionLines[0], 'x2'), expectedMonthEndX, 0.00005) &&
    close(renderedNumber(cutoffLines[0], 'x1'), expectedCutoffX, 0.00005) &&
    close(renderedNumber(cutoffLines[0], 'x2'), expectedCutoffX, 0.00005) &&
    close(renderedNumber(actualDots[0], 'cx'), expectedCutoffX, 0.00005) &&
    nullableClose(renderedNullableNumber(charts[0], 'data-attributed-total'), data.timelineAllocated, 0.00005) &&
    close(renderedNumber(charts[0], 'data-cost-total'), data.dailyCostTotal, 0.00005) &&
    charts[0]['data-attributed-partial'] === String(data.attributedPartial) &&
    charts[0]['data-attributed-evidence-state'] === data.attributedEvidenceState &&
    nullableClose(renderedNullableNumber(charts[0], 'data-projected-attributed'), data.projectedAttributed, 0.00005) &&
    charts[0]['data-projected-attributed-partial'] === String(data.attributedPartial) &&
    nullableClose(renderedNullableNumber(charts[0], 'data-current-cumulative-attributed-usd'), data.currentCumulativeAttributed, 0.00005) &&
    charts[0]['data-current-cumulative-attributed-partial'] === String(currentAttributedIncomplete) &&
    charts[0]['data-current-cumulative-attributed-evidence-state'] ===
      (data.currentCumulativeAttributed === null ? 'unavailable' : (currentAttributedIncomplete ? 'partial' : 'complete')) &&
    attributedProjectionLines.length === (data.projectedAttributed === null ? 0 : 1) &&
    attributedPaths.length === (data.currentCumulativeAttributed === null ? 0 : 1) &&
    (data.currentCumulativeAttributed === null || (
      attributedPathEnd && close(attributedPathEnd.x, expectedCutoffX, 0.01)
    )) &&
    attributedDots.length === (data.currentCumulativeAttributed === null ? 0 : 1) &&
    (data.projectedAttributed === null || (
      close(renderedNumber(attributedProjectionLines[0], 'x1'), expectedCutoffX, 0.00005) &&
      close(renderedNumber(attributedProjectionLines[0], 'x2'), expectedMonthEndX, 0.00005) &&
      attributedPathEnd && close(attributedPathEnd.x, renderedNumber(attributedProjectionLines[0], 'x1'), 0.01)
    )) &&
    (data.currentCumulativeAttributed === null || (
      close(renderedNumber(attributedDots[0], 'cx'), expectedCutoffX, 0.00005) &&
      attributedPathEnd && close(attributedPathEnd.x, renderedNumber(attributedDots[0], 'cx'), 0.01)
    )) &&
    nullableClose(renderedNullableNumber(pace[0], 'data-current-percent'), data.currentPercent, 0.00005) &&
    nullableClose(renderedNullableNumber(pace[0], 'data-projected-percent'), data.projectedPercent, 0.00005) &&
    close(renderedNumber(pace[0], 'data-target-usd'), data.globalTarget, 0.00005) &&
    close(renderedNumber(pace[0], 'data-elapsed-days'), data.elapsedDays, 0.00005) &&
    close(renderedNumber(pace[0], 'data-month-days'), data.daysInMonth, 0.00005) &&
    close(renderedNumber(pace[0], 'data-elapsed-percent'), data.elapsedMonthPercent, 0.00005);
  const insightByName = new Map(insightCards.map(row => [row['data-insight'], row]));
  const projectedInsight = insightByName.get('projected-attributed-landing');
  const alignmentInsight = insightByName.get('cost-management-attribution-alignment');
  const concentrationInsight = insightByName.get('leading-model-concentration');
  const workdayInsight = insightByName.get('weekday-business-hours-token-share');
  checks.monthlyInsightCardsMatch = insightCards.length === 4 && projectedInsight && alignmentInsight && concentrationInsight && workdayInsight &&
    nullableClose(renderedNullableNumber(projectedInsight, 'data-value-usd'), data.projectedAttributed, 0.00005) &&
    nullableClose(renderedNullableNumber(projectedInsight, 'data-percent'), data.projectedPercent, 0.00005) &&
    projectedInsight['data-partial-evidence'] === String(data.attributedPartial) &&
    projectedInsight['data-evidence-state'] === data.attributedEvidenceState &&
    nullableClose(renderedNullableNumber(alignmentInsight, 'data-value-percent'), data.costAlignmentPercent, 0.00005) &&
    nullableClose(renderedNullableNumber(alignmentInsight, 'data-unattributed-usd'), data.unattributedActual, 0.00005) &&
    concentrationInsight['data-model'] === (data.leadingModel ? data.leadingModel.model : '') &&
    nullableClose(renderedNullableNumber(concentrationInsight, 'data-value-percent'), data.leadingModelPercent, 0.00005) &&
    nullableClose(renderedNullableNumber(concentrationInsight, 'data-attributed-usd'), data.leadingModel ? data.leadingModel.attributed : null, 0.00005) &&
    nullableClose(renderedNullableNumber(workdayInsight, 'data-value-percent'), data.weekdayBusinessHoursPercent, 0.00005) &&
    close(renderedNumber(workdayInsight, 'data-tokens'), data.weekdayBusinessHoursTokens, 0.5) &&
    close(renderedNumber(workdayInsight, 'data-total-tokens'), data.hourlyTokens, 0.5) &&
    close(renderedNumber(workdayInsight, 'data-window-start-hour'), 8, 0.00005) &&
    close(renderedNumber(workdayInsight, 'data-window-end-hour'), 17, 0.00005);
  const visibleInsightByName = new Map(visibleInsightCards.map(row => [row.attributes['data-insight'], row]));
  const visibleProjectedInsight = visibleInsightByName.get('projected-attributed-landing');
  const visibleAlignmentInsight = visibleInsightByName.get('cost-management-attribution-alignment');
  const visibleConcentrationInsight = visibleInsightByName.get('leading-model-concentration');
  const visibleWorkdayInsight = visibleInsightByName.get('weekday-business-hours-token-share');
  checks.monthlyInsightVisibleValuesMatch = visibleInsightCards.length === 4 && visibleProjectedInsight && visibleAlignmentInsight &&
    visibleConcentrationInsight && visibleWorkdayInsight &&
    childText(visibleProjectedInsight.body, 'b') === formatMoney(data.projectedAttributed) &&
    childText(visibleProjectedInsight.body, 'small') === `${data.projectedPercent === null ? 'Not available' : `${formatNumber(data.projectedPercent, 2)}% of distinct-caller target`} · ${projectionDirection}` &&
    childText(visibleAlignmentInsight.body, 'b') === (data.costAlignmentPercent === null ? 'Not available' : `${formatNumber(data.costAlignmentPercent, 2)}%`) &&
    childText(visibleAlignmentInsight.body, 'small') === (data.unattributedActual === null ? 'Attribution unavailable; resource-level difference cannot be calculated' : `${formatMoney(data.unattributedActual)} remains resource-level actual outside caller attribution`) &&
    childText(visibleConcentrationInsight.body, 'b') === (data.leadingModelPercent === null ? 'Not available' : `${formatNumber(data.leadingModelPercent, 2)}%`) &&
    childText(visibleConcentrationInsight.body, 'small') === `${data.leadingModel ? data.leadingModel.model : 'No model'} · share of attributed actual, not token or reference volume` &&
    childText(visibleWorkdayInsight.body, 'b') === (data.weekdayBusinessHoursPercent === null ? 'Not available' : `${formatNumber(data.weekdayBusinessHoursPercent, 2)}%`) &&
    childText(visibleWorkdayInsight.body, 'small') === `${formatTokens(data.weekdayBusinessHoursTokens)} of ${formatTokens(data.hourlyTokens)} source tokens · weekdays in ${data.metadata.localTimeZone}`;
  const runwayByName = new Map(runwayItems.map(row => [row['data-pace'], row]));
  const targetRunway = runwayByName.get('distinct-caller-target');
  const peakAttributedRunway = runwayByName.get('peak-attributed-day');
  const peakActualRunway = runwayByName.get('peak-cost-management-day');
  const elapsedRunway = runwayByName.get('elapsed-month');
  checks.runwayStripMatches = runwayItems.length === 4 && targetRunway && peakAttributedRunway && peakActualRunway && elapsedRunway &&
    nullableClose(renderedNullableNumber(targetRunway, 'data-current-percent'), data.currentPercent, 0.00005) &&
    nullableClose(renderedNullableNumber(targetRunway, 'data-projected-percent'), data.projectedPercent, 0.00005) &&
    close(renderedNumber(targetRunway, 'data-target-usd'), data.globalTarget, 0.00005) &&
    targetRunway['data-partial-evidence'] === String(data.attributedPartial) &&
    targetRunway['data-evidence-state'] === data.attributedEvidenceState &&
    peakAttributedRunway['data-day-utc'] === (data.peakAttributedDay ? data.peakAttributedDay.dayUtc : '') &&
    nullableClose(renderedNullableNumber(peakAttributedRunway, 'data-value-usd'), data.peakAttributedDay ? data.peakAttributedDay.valueUsd : null, 0.00005) &&
    peakActualRunway['data-day-utc'] === (data.peakActualDay ? data.peakActualDay.dayUtc : '') &&
    nullableClose(renderedNullableNumber(peakActualRunway, 'data-value-usd'), data.peakActualDay ? data.peakActualDay.valueUsd : null, 0.00005) &&
    close(renderedNumber(elapsedRunway, 'data-elapsed-days'), data.elapsedDays, 0.00005) &&
    close(renderedNumber(elapsedRunway, 'data-month-days'), data.daysInMonth, 0.00005) &&
    close(renderedNumber(elapsedRunway, 'data-value-percent'), data.elapsedMonthPercent, 0.00005);
  const visibleRunwayByName = new Map(visibleRunwayItems.map(row => [row.attributes['data-pace'], row]));
  const visibleTargetRunway = visibleRunwayByName.get('distinct-caller-target');
  const visiblePeakAttributedRunway = visibleRunwayByName.get('peak-attributed-day');
  const visiblePeakActualRunway = visibleRunwayByName.get('peak-cost-management-day');
  const visibleElapsedRunway = visibleRunwayByName.get('elapsed-month');
  checks.runwayVisibleValuesMatch = visibleRunwayItems.length === 4 && visibleTargetRunway && visiblePeakAttributedRunway &&
    visiblePeakActualRunway && visibleElapsedRunway &&
    childText(visibleTargetRunway.body, 'b') === `${data.currentPercent === null ? 'Not available' : `${formatNumber(data.currentPercent, 2)}% now`} · ${data.projectedPercent === null ? 'Not available' : `${formatNumber(data.projectedPercent, 2)}% projected`}` &&
    childText(visibleTargetRunway.body, 'small') === `${formatMoney(data.globalTarget)} target · ${data.attributedPartial ? 'partial-evidence projection is directional, not forecast' : 'projection is directional, not forecast'}` &&
    childText(visiblePeakAttributedRunway.body, 'b') === formatMoney(data.peakAttributedDay ? data.peakAttributedDay.valueUsd : null) &&
    childText(visiblePeakAttributedRunway.body, 'small') === `${data.peakAttributedDay ? data.peakAttributedDay.dayUtc : 'Not available'} · UTC attributed actual` &&
    childText(visiblePeakActualRunway.body, 'b') === formatMoney(data.peakActualDay ? data.peakActualDay.valueUsd : null) &&
    childText(visiblePeakActualRunway.body, 'small') === `${data.peakActualDay ? data.peakActualDay.dayUtc : 'Not available'} · source UsageDate` &&
    childText(visibleElapsedRunway.body, 'b') === `${formatNumber(data.elapsedMonthPercent, 2)}%` &&
    childText(visibleElapsedRunway.body, 'small') === `${formatNumber(data.elapsedDays, 3)} of ${data.daysInMonth} UTC calendar days`;
  checks.modelPortfolioMatches = modelRows.length === data.modelPortfolio.length && modelRows.every((row, index) => {
    const source = data.modelPortfolio[index];
    const share = data.timelineAllocated ? 100 * source.attributed / data.timelineAllocated : 0;
    return row['data-model'] === source.model && nullableClose(renderedNullableNumber(row, 'data-attributed'), source.attributed, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-share'), source.attributed === null || !data.timelineAllocated ? null : share, 0.00005) && close(renderedNumber(row, 'data-tokens'), source.tokens, 0.5) &&
      close(renderedNumber(row, 'data-active-days'), source.days.size, 0.00005);
  });
  checks.heatmapMatches = heatCells.length === 91 && heatCells.every(row => {
    const day = renderedNumber(row, 'data-day');
    const hour = renderedNumber(row, 'data-hour');
    return close(renderedNumber(row, 'data-tokens'), data.heat.get(`${day}-${hour}`) || 0, 0.5);
  });
  const renderedDays = new Map(dailyPoints.map(row => [row['data-day'], row]));
  const expectedDays = new Set(data.observedDailyKeys);
  let expectedCumulativeAttributed = null;
  let expectedCumulativePartial = false;
  const expectedDayEvidence = new Map();
  for (const key of data.observedDailyKeys) {
    const value = data.attributedByDay.has(key) ? data.attributedByDay.get(key) : null;
    const partial = !(data.attributedRowCountByDay.get(key) > 0) || data.attributedCompleteByDay.get(key) === false;
    if (partial) expectedCumulativePartial = true;
    if (value !== null) expectedCumulativeAttributed = expectedCumulativeAttributed === null ? value : expectedCumulativeAttributed + value;
    expectedDayEvidence.set(key, {
      value,
      partial,
      state: value === null ? 'unavailable' : (partial ? 'partial' : 'complete'),
      cumulative: expectedCumulativeAttributed,
      cumulativePartial: expectedCumulativePartial,
      cumulativeState: expectedCumulativeAttributed === null ? 'unavailable' : (expectedCumulativePartial ? 'partial' : 'complete')
    });
  }
  checks.dailyPointsMatch = expectedDays.size > 0 && renderedDays.size === expectedDays.size && [...expectedDays].every(key => {
    const row = renderedDays.get(key);
    const expected = expectedDayEvidence.get(key);
    return row && close(renderedNumber(row, 'data-cost'), data.costByDay.get(key) || 0, 0.00005) &&
      nullableClose(renderedNullableNumber(row, 'data-attributed'), expected.value, 0.00005) &&
      row['data-attributed-value-available'] === String(expected.value !== null) &&
      row['data-attributed-partial'] === String(expected.partial) && row['data-attributed-evidence-state'] === expected.state &&
      nullableClose(renderedNullableNumber(row, 'data-cumulative-attributed-usd'), expected.cumulative, 0.00005) &&
      row['data-cumulative-attributed-partial'] === String(expected.cumulativePartial) &&
      row['data-cumulative-attributed-evidence-state'] === expected.cumulativeState;
  }) && attributedDailyBars.length === [...expectedDayEvidence.values()].filter(day => day.value !== null).length &&
    actualDailyBars.length === expectedDays.size && dailyBarClips.length === 1 &&
    close(renderedNumber(dailyBarClips[0], 'data-cutoff-x'), expectedCutoffX, 0.01) &&
    actualDailyBars.every(bar => renderedNumber(bar, 'x') <= expectedCutoffX + 0.00005) &&
    attributedDailyBars.every(bar => renderedNumber(bar, 'x') <= expectedCutoffX + 0.00005) &&
    close(renderedNumber(actualDailyBars.at(-1), 'x') + renderedNumber(actualDailyBars.at(-1), 'width'), expectedCutoffX, 0.01) &&
    (attributedDailyBars.length === 0 || !data.observedDailyKeys.at(-1) ||
      data.attributedByDay.has(data.observedDailyKeys.at(-1)) === false ||
      close(renderedNumber(attributedDailyBars.at(-1), 'x'), expectedCutoffX, 0.01));
  const text = visibleText(html);
  checks.classificationNoticeRendered = text.includes(data.metadata.classificationNotice);
  checks.accountingLabelsRendered = /Cost Management(?: MTD)? actual/i.test(text) && /attributed actual/i.test(text) &&
    /reference.{0,40}diagnostic/i.test(text) && /non-additive/i.test(text);
  checks.demandLabelsRendered = text.includes('MTD TOTALS · NOT AVERAGES') && /not an average/i.test(text) &&
    /largest cumulative recurring hour/i.test(text) && /largest single one-hour block/i.test(text) && /not the data cutoff/i.test(text);
  checks.projectionQualified = /directional/i.test(text) && /not (?:a )?forecast/i.test(text) &&
    (!data.attributedPartial || /partial evidence.{0,100}missing values are excluded, not zero-filled/i.test(text));
  checks.monthlyInsightsQualified = /projected attributed landing/i.test(text) && /Cost Management attribution alignment/i.test(text) &&
    /(?:resource-level actual outside caller attribution|resource-level difference cannot be calculated)/i.test(text) && /Leading model concentration/i.test(text) &&
    /share of attributed actual, not token or reference volume/i.test(text) && /Weekday 08:00–17:59 token share/i.test(text) &&
    /Peak attributed day/i.test(text) && /Peak Cost Management day/i.test(text) && /Month elapsed/i.test(text);
  checks.noExternalResources = !/(?:src|href)\s*=\s*["'](?:https?:)?\/\//i.test(html);
  checks.noExecutableHtml = !/<script\b|\bon\w+\s*=|javascript:/i.test(html);

  const failed = Object.entries(checks).filter(([, passed]) => !passed).map(([name]) => name);
  return {
    passed: failed.length === 0,
    checks,
    failed,
    metrics: {
      callerMembershipRows: data.callers.length,
      distinctCallerCount: data.identities.size,
      multiGroupCallerCount: data.identityRows.filter(row => row.tiers.size > 1).length,
      globalTargetUsd: data.globalTarget,
      nonAdditiveMembershipTargetUsd: data.membershipTarget,
      costManagementActualUsd: data.actualCost,
      attributedActualUsd: data.allocated,
      referenceEquivalentUsd: data.reference,
      projectedAttributedUsd: data.projectedAttributed,
      currentTargetUtilizationPercent: data.currentPercent,
      projectedTargetUtilizationPercent: data.projectedPercent,
      costAttributionAlignmentPercent: data.costAlignmentPercent,
      unattributedActualUsd: data.unattributedActual,
      leadingModel: data.leadingModel ? data.leadingModel.model : null,
      leadingModelAttributedSharePercent: data.leadingModelPercent,
      weekdayBusinessHoursTokens: data.weekdayBusinessHoursTokens,
      weekdayBusinessHoursTokenSharePercent: data.weekdayBusinessHoursPercent,
      peakAttributedDay: data.peakAttributedDay,
      peakCostManagementDay: data.peakActualDay,
      elapsedDays: data.elapsedDays,
      monthDays: data.daysInMonth,
      elapsedMonthPercent: data.elapsedMonthPercent
    }
  };
}

function isInsideRepository(candidate) {
  const repositoryRoot = path.resolve(__dirname, '..') + path.sep;
  const resolved = path.resolve(candidate);
  return process.platform === 'win32'
    ? resolved.toLowerCase().startsWith(repositoryRoot.toLowerCase())
    : resolved.startsWith(repositoryRoot);
}

function assertExternalExistingPath(inputPath, name) {
  const resolved = path.resolve(inputPath);
  if (isInsideRepository(resolved)) throw new Error(`${name} must remain outside the source checkout.`);
  if (!fs.statSync(resolved).isFile()) throw new Error(`${name} must be a file.`);
  return resolved;
}

function assertExternalNewPath(outputPath) {
  const destination = path.resolve(outputPath);
  if (isInsideRepository(destination)) throw new Error('Verification audits must be written outside the source checkout.');
  if (!fs.existsSync(path.dirname(destination))) throw new Error('The audit output directory must already exist.');
  if (fs.existsSync(destination)) throw new Error('Verification audits are immutable; choose a new filename.');
  return destination;
}

function main(argv) {
  if (argv.length !== 3) throw new Error('Usage: node verify-apim-executive-report.js BUNDLE.json REPORT.html AUDIT.json');
  const bundlePath = assertExternalExistingPath(argv[0], 'The prepared report bundle');
  const htmlPath = assertExternalExistingPath(argv[1], 'The rendered report');
  const auditPath = path.resolve(argv[2]);
  const bundleBytes = fs.readFileSync(bundlePath);
  const htmlBytes = fs.readFileSync(htmlPath);
  const result = verify(JSON.parse(bundleBytes.toString('utf8').replace(/^\uFEFF/, '')), htmlBytes.toString('utf8'));
  const audit = {
    schemaVersion: 1,
    verifiedAtUtc: new Date().toISOString(),
    inputs: {
      bundle: {fileName: path.basename(bundlePath), sha256: sha256(bundleBytes)},
      html: {fileName: path.basename(htmlPath), sha256: sha256(htmlBytes)}
    },
    ...result
  };
  const destination = assertExternalNewPath(auditPath);
  fs.writeFileSync(destination, `${JSON.stringify(audit, null, 2)}\n`, {encoding: 'utf8', flag: 'wx'});
  if (!result.passed) throw new Error(`Executive report verification failed: ${result.failed.join(', ')}`);
  process.stdout.write(`${destination}\n`);
}

if (require.main === module) {
  try { main(process.argv.slice(2)); } catch (error) { console.error(error.message); process.exitCode = 1; }
}

module.exports = {aggregate, verify, dayKey, tagsWithClass};
