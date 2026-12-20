/**
 * Local model catalog helpers for the settings picker.
 *
 * The catalog data comes from yap-core (`models.catalog`), which ships the
 * same `catalog.json` as `@handy-computer/models` and refreshes it from the
 * network. Grades, picks, and speeds always come from the package's own
 * helpers so they match Handy and T3 Code exactly.
 */

import {
  bestScore,
  catalog as bundledCatalog,
  createCatalog,
  displayLanguage,
  languageIdentity,
  modelFile,
  modelMatchesLanguage,
  modelsForEngine,
  TRANSCRIBE_CPP_VERSION,
  type Catalog,
  type CatalogData,
  type CatalogModel,
  type RecommendationRole,
} from '@handy-computer/models';

export type { Catalog, CatalogData, CatalogModel, RecommendationRole };

export type LocalModelSort = 'recommended' | 'accuracy' | 'speed' | 'size';

export const localModelSorts: Array<{ value: LocalModelSort; label: string }> = [
  { value: 'recommended', label: 'Recommended' },
  { value: 'accuracy', label: 'Accuracy' },
  { value: 'speed', label: 'Speed' },
  { value: 'size', label: 'Size' },
];

export const roleLabels: Record<RecommendationRole, string> = {
  best: 'Recommended',
  fast: 'Faster',
  accurate: 'More accurate',
};

const roleOrder: RecommendationRole[] = ['best', 'fast', 'accurate'];

export interface LocalCatalogResponse {
  catalog: CatalogData;
  engineVersion: string;
}

export interface InstalledLocalModel {
  id: string;
  quant: string;
  fileName: string;
  path: string;
  sizeBytes: number;
}

export interface LocalModelList {
  modelsDir: string;
  installed: InstalledLocalModel[];
}

export type LocalDownloadStatus =
  | 'started'
  | 'progress'
  | 'verifying'
  | 'finished'
  | 'error'
  | 'cancelled';

export interface LocalDownloadEvent {
  id: string;
  quant?: string;
  fileName?: string;
  status: LocalDownloadStatus;
  transferred?: number;
  total?: number;
  percent?: number;
  error?: string;
}

export interface InspectedLocalModel {
  path: string;
  name: string;
  streaming: boolean;
  languages: string[];
}

export interface LoadedCatalog {
  catalog: Catalog;
  engineVersion: string;
}

/** The catalog bundled into the settings UI, used when the core can't answer. */
export function bundledLocalCatalog(): LoadedCatalog {
  return { catalog: bundledCatalog, engineVersion: TRANSCRIBE_CPP_VERSION };
}

export function catalogFromResponse(response: LocalCatalogResponse | null | undefined): LoadedCatalog {
  if (!response?.catalog || !Array.isArray(response.catalog.models)) {
    return bundledLocalCatalog();
  }
  try {
    return {
      catalog: createCatalog(response.catalog),
      engineVersion: response.engineVersion || TRANSCRIBE_CPP_VERSION,
    };
  } catch (error) {
    console.error('Invalid model catalog from yap-core, using the bundled one:', error);
    return bundledLocalCatalog();
  }
}

/** Speech models this engine can load. */
export function loadableAsrModels(loaded: LoadedCatalog): CatalogModel[] {
  return modelsForEngine(
    loaded.catalog.models.filter((model) => model.role === 'asr'),
    loaded.engineVersion,
  );
}

/** Every language spoken by a loadable speech model, by identity, sorted by name. */
export function catalogLanguages(loaded: LoadedCatalog): Array<{ code: string; label: string }> {
  const codes = new Set<string>();
  for (const model of loadableAsrModels(loaded)) {
    for (const language of model.languages) {
      const code = languageIdentity(language);
      if (code) codes.add(code);
    }
  }
  return [...codes]
    .map((code) => ({ code, label: languageLabel(code) }))
    .sort((a, b) => a.label.localeCompare(b.label));
}

export function languageLabel(code: string): string {
  return displayLanguage(code);
}

/** The picker's starting language: the speech locale's primary subtag, else English. */
export function defaultPickerLanguage(speechLocale: string, available: Array<{ code: string }>): string {
  const primary = languageIdentity(speechLocale || '');
  if (primary && available.some((language) => language.code === primary)) return primary;
  return 'en';
}

export interface LocalModelRow {
  model: CatalogModel;
  roles: RecommendationRole[];
  /** One entry per chosen language (at most two shown). */
  grades: Array<{ language: string; label: string; error: number }>;
  waitSeconds?: number;
  sizeBytes: number;
}

interface RowOptions {
  languages: readonly string[];
  query: string;
  sort: LocalModelSort;
  showAll: boolean;
}

const searchTextCache = new WeakMap<CatalogModel, string>();

function searchText(model: CatalogModel): string {
  let text = searchTextCache.get(model);
  if (text === undefined) {
    text = [model.id, model.name, model.description, model.family, model.parameters ?? '']
      .join(' ')
      .toLowerCase();
    searchTextCache.set(model, text);
  }
  return text;
}

/** Download size of the model's chosen quant, or 0 when the catalog lacks it. */
export function modelFileSize(model: CatalogModel): number {
  try {
    return modelFile(model).size;
  } catch {
    return 0;
  }
}

function errorFor(loaded: LoadedCatalog, model: CatalogModel, language: string): number | undefined {
  return loaded.catalog.data.results[model.id]?.accuracy[languageIdentity(language)]?.error;
}

/** Geometric-mean error and the worst language's error, when every chosen language is measured. */
function benchmarkError(
  loaded: LoadedCatalog,
  model: CatalogModel,
  languages: readonly string[],
): { error: number; worstError: number } | undefined {
  if (languages.length === 0) return undefined;
  const errors: number[] = [];
  for (const language of languages) {
    const error = errorFor(loaded, model, language);
    if (error === undefined) return undefined;
    errors.push(error);
  }
  const logMean = errors.reduce((sum, error) => sum + Math.log(Math.max(error, 0.01)), 0) / errors.length;
  return { error: Math.exp(logMean), worstError: Math.max(...errors) };
}

function compareOptional(a: number | undefined, b: number | undefined): number {
  if (a === undefined && b === undefined) return 0;
  if (a === undefined) return 1;
  if (b === undefined) return -1;
  return a - b;
}

function uniqueLanguages(languages: readonly string[]): string[] {
  return [...new Set(languages.map(languageIdentity))];
}

/** The package's Best, Fast, and Accurate picks for the chosen languages, by model id. */
export function recommendedRoles(
  loaded: LoadedCatalog,
  chosenLanguages: readonly string[],
): Map<string, RecommendationRole[]> {
  const languages = uniqueLanguages(chosenLanguages);
  const rolesById = new Map<string, RecommendationRole[]>();
  if (languages.length === 0) return rolesById;
  for (const pick of loaded.catalog.recommend(languages, { engineVersion: loaded.engineVersion })) {
    if (pick.status === 'unsupported' || pick.status === 'unbenchmarked') continue;
    const roles = roleOrder.filter((role) => pick.roles.includes(role));
    if (roles.length > 0) rolesById.set(pick.model.id, roles);
  }
  return rolesById;
}

/**
 * The rows to show, filtered and sorted.
 *
 * Recommended: the package's Best, Fast, and Accurate picks first, then
 * every other measured model by the package's Best score (the same balance
 * of accuracy and wait), then unmeasured models in catalog order.
 */
export function localModelRows(
  loaded: LoadedCatalog,
  options: RowOptions,
  rolesById: Map<string, RecommendationRole[]> = recommendedRoles(loaded, options.languages),
): LocalModelRow[] {
  const languages = uniqueLanguages(options.languages);
  const query = options.query.trim().toLowerCase();
  const catalog = loaded.catalog;

  const pool = loadableAsrModels(loaded)
    .filter((model) => options.showAll || model.curated)
    .filter((model) => languages.every((language) => modelMatchesLanguage(model, language)))
    .filter((model) => !query || query.split(/\s+/).every((term) => searchText(model).includes(term)));

  const catalogIndex = new Map(catalog.models.map((model, index) => [model.id, index]));
  const rows = pool.map((model) => {
    const measured = benchmarkError(loaded, model, languages);
    const waitSeconds = catalog.modelWaitSeconds(model, 'accelerated');
    const grades = languages.slice(0, 2).flatMap((language) => {
      const grade = catalog.languageAccuracyGrade(model, language);
      const error = errorFor(loaded, model, language);
      return grade && error !== undefined ? [{ language, label: grade.label, error }] : [];
    });
    const score = measured && waitSeconds !== undefined
      ? bestScore(catalog.methodology, {
        error: measured.error,
        worstError: measured.worstError,
        waitSeconds,
        streaming: model.capabilities.streaming,
      })
      : undefined;
    return {
      row: {
        model,
        roles: rolesById.get(model.id) ?? [],
        grades,
        waitSeconds,
        sizeBytes: modelFileSize(model),
      } satisfies LocalModelRow,
      error: measured?.error,
      usable: measured ? measured.worstError < catalog.methodology.maxLanguageErrorPercent : false,
      score,
      index: catalogIndex.get(model.id) ?? Number.MAX_SAFE_INTEGER,
    };
  });

  const pickRank = (row: LocalModelRow) => {
    const first = row.roles[0];
    return first ? roleOrder.indexOf(first) : roleOrder.length;
  };

  rows.sort((a, b) => {
    switch (options.sort) {
      case 'accuracy':
        return compareOptional(a.error, b.error) || a.index - b.index;
      case 'speed':
        return compareOptional(a.row.waitSeconds, b.row.waitSeconds) || a.index - b.index;
      case 'size':
        return a.row.sizeBytes - b.row.sizeBytes || a.index - b.index;
      case 'recommended':
      default:
        return (
          pickRank(a.row) - pickRank(b.row) ||
          Number(b.usable) - Number(a.usable) ||
          compareOptional(a.score, b.score) ||
          Number(b.row.model.curated) - Number(a.row.model.curated) ||
          a.index - b.index
        );
    }
  });

  return rows.map((entry) => entry.row);
}

/** "697 MB", matching how Handy and T3 Code show model sizes. */
export function formatModelSize(bytes: number): string {
  if (!bytes) return '';
  const mebibytes = bytes / 1024 ** 2;
  if (mebibytes >= 10 * 1024) return `${(mebibytes / 1024).toFixed(0)} GB`;
  return `${Math.round(mebibytes)} MB`;
}

export function formatWaitSeconds(seconds: number): string {
  return seconds >= 10 ? seconds.toFixed(1) : seconds.toFixed(2);
}

export function formatErrorPercent(error: number): string {
  return `${Number(error.toFixed(2))}%`;
}

/** A txModel value that points at a file rather than a catalog id. Matches yap-core's `looks_like_path`. */
export function isModelPath(value: string): boolean {
  const trimmed = value.trim();
  return (
    trimmed.includes('/') ||
    trimmed.includes('\\') ||
    trimmed.startsWith('~') ||
    trimmed.endsWith('.gguf') ||
    trimmed.endsWith('.bin')
  );
}

export function fileNameFromPath(value: string): string {
  return value.trim().split(/[\\/]/).filter(Boolean).pop() ?? value.trim();
}
