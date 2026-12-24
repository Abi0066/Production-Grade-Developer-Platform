// Test de charge « zéro downtime » (phase 7).
//
// Débit constant (constant-arrival-rate) : k6 envoie RATE requêtes par
// seconde quoi que réponde le service. Avec un nombre fixe d'utilisateurs, un
// service lent recevrait moins de requêtes et l'indisponibilité serait
// sous-estimée.
//
// Une requête est en échec si elle n'obtient pas un 200 : erreur 5xx,
// connexion refusée, coupée, ou plus de 5 s. Aucune nouvelle tentative : une
// erreur masquée par un retry ne serait pas comptée.
//
//   RATE=50  DURATION=90s  EXPECT_ZERO=1|0
//
// EXPECT_ZERO=1 : le test échoue à la première requête perdue, ou si k6 n'a
// pas pu tenir le débit (dropped_iterations). EXPECT_ZERO=0 : il mesure
// seulement (release v3, cassée exprès).
import http from 'k6/http';
import { Counter } from 'k6/metrics';

const URL = __ENV.URL || 'http://127.0.0.1:8080/api/orders';
const RATE = Number(__ENV.RATE || 50);
const EXPECT_ZERO = (__ENV.EXPECT_ZERO || '1') === '1';

// La version qui a répondu vient de l'en-tête x-app-version. « none » : pas de
// réponse de l'application (connexion coupée, ou erreur produite par Envoy).
const VERSIONS = ['v1', 'v2', 'v3', 'none'];
const ok = {};
const ko = {};
for (const v of VERSIONS) {
  ok[v] = new Counter(`ok_${v}`);
  ko[v] = new Counter(`failed_${v}`);
}

export const options = {
  scenarios: {
    steady: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: __ENV.DURATION || '90s',
      preAllocatedVUs: RATE,
      maxVUs: RATE * 6,
    },
  },
  thresholds: EXPECT_ZERO
    ? { http_req_failed: ['rate==0'], dropped_iterations: ['count==0'] }
    : {},
  summaryTrendStats: ['med', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const started = new Date().toISOString();
  const res = http.get(URL, { headers: { Host: 'orders.local' }, timeout: '5s' });
  const header = res.headers['X-App-Version'];
  const version = VERSIONS.includes(header) ? header : 'none';
  if (res.status === 200) {
    ok[version].add(1);
    return;
  }
  ko[version].add(1);
  // Heure de départ de la requête, pas de son échec : un timeout de 5 s
  // accuserait sinon un événement postérieur. scripts/drain-test.sh en tire la
  // chronologie des erreurs.
  if (EXPECT_ZERO) console.error(`KO ${started} status=${res.status} version=${version}`);
}

export function handleSummary(data) {
  const m = data.metrics;
  const count = (name) => (m[name] ? m[name].values.count : 0);
  const total = count('http_reqs');
  const failed = VERSIONS.reduce((n, v) => n + count(`failed_${v}`), 0);
  const d = m.http_req_duration.values;
  const lines = [
    `requêtes envoyées      : ${total} (${m.http_reqs.values.rate.toFixed(1)}/s, cible ${RATE}/s)`,
    `requêtes en échec      : ${failed} (${((100 * failed) / total).toFixed(3)} %)`,
    `itérations non lancées : ${count('dropped_iterations')}`,
    `latence                : médiane ${d.med.toFixed(1)} ms, p95 ${d['p(95)'].toFixed(1)} ms, p99 ${d['p(99)'].toFixed(1)} ms, max ${d.max.toFixed(1)} ms`,
  ];
  for (const v of VERSIONS) {
    const good = count(`ok_${v}`);
    const bad = count(`failed_${v}`);
    if (good + bad > 0) lines.push(`  réponses ${v.padEnd(4)}        : ${good} OK, ${bad} en échec`);
  }
  if (EXPECT_ZERO) {
    const dropped = count('dropped_iterations');
    lines.push(`verdict                : ${failed === 0 && dropped === 0 ? 'ZÉRO requête perdue' : 'ÉCHEC, des requêtes ont été perdues'}`);
  }
  return { stdout: `${lines.join('\n')}\n` };
}
