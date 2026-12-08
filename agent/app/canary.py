"""Le pont entre le canary et l'agent : pourquoi Argo Rollouts a reculé.

Quand l'analyse Prometheus d'un canary échoue, Argo Rollouts retire le canary
de lui-même : le trafic revient sur la version stable, sans intervention. Il
ne reste rien à corriger dans le cluster ; il reste à expliquer *pourquoi* la
version a été refusée, et *quel commit* l'a introduite.

Même règle que `diagnosis` : **le code décide, le LLM explique.**

  - la métrique en échec, la valeur mesurée et le seuil sont lus dans
    l'AnalysisRun (champs structurés), pas devinés par le modèle ;
  - le commit est celui qu'Argo CD a synchronisé (`status.sync.revision` de
    l'Application qui suit le Rollout) ;
  - le LLM reçoit ce verdict et le rédige. Aucune correction automatique :
    Argo Rollouts a déjà annulé, et la correction d'une version passe par Git.

Le module ne fait aucun appel réseau dans ses fonctions de décision
(`metric_results`, `diagnose_canary`) : elles prennent des dictionnaires,
ce qui les rend testables avec un AnalysisRun réel figé dans les tests.
"""

from __future__ import annotations

import logging
import re
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Tuple

from .diagnosis import Verdict

log = logging.getLogger(__name__)

ARGO_GROUP = "argoproj.io"
ARGO_VERSION = "v1alpha1"
ARGOCD_NAMESPACE = "argocd"
ARGOCD_TRACKING_ANNOTATION = "argocd.argoproj.io/tracking-id"
POD_HASH_LABEL = "rollouts-pod-template-hash"

# `result[0] >= 0.95`, `result[0] > 0`... : la forme des conditions de nos
# AnalysisTemplates. Une condition plus riche (`&&`, `all(...)`) n'est pas
# interprétée : le seuil reste alors inconnu, et le verdict le dit.
_CONDITION = re.compile(r"^\s*result\[0\]\s*(>=|<=|==|!=|>|<)\s*(-?[0-9]*\.?[0-9]+)\s*$")


@dataclass
class MetricResult:
    """Le résultat d'une métrique d'analyse, tel qu'Argo Rollouts l'a noté."""

    name: str
    phase: str
    # Dernière valeur mesurée, convertie en nombre si possible.
    measured: Optional[float]
    # La valeur brute (`[0.42]` pour un vecteur Prometheus).
    raw_value: Optional[str]
    condition: Optional[str]
    operator: Optional[str]
    threshold: Optional[float]
    failed: int = 0
    errors: int = 0
    failure_limit: Optional[int] = None
    message: Optional[str] = None


@dataclass
class CanaryContext:
    """Tout ce qui permet de dire pourquoi le canary a été retiré."""

    rollout: str
    namespace: str
    rollout_phase: Optional[str] = None
    rollout_message: Optional[str] = None
    canary_hash: Optional[str] = None
    stable_hash: Optional[str] = None
    canary_image: Optional[str] = None
    canary_version: Optional[str] = None
    analysis_run: Optional[str] = None
    analysis_phase: Optional[str] = None
    analysis_message: Optional[str] = None
    metrics: List[MetricResult] = field(default_factory=list)
    argocd_app: Optional[str] = None
    revision: Optional[str] = None
    errors: List[str] = field(default_factory=list)

    @property
    def short_revision(self) -> Optional[str]:
        return self.revision[:7] if self.revision else None

    def to_prompt_context(self) -> str:
        """Les preuves, en texte, pour le prompt du LLM."""
        parts = [
            f"ROLLOUT : {self.namespace}/{self.rollout}",
            f"PHASE DU ROLLOUT : {self.rollout_phase or 'inconnue'}",
        ]
        if self.rollout_message:
            parts.append(f"MESSAGE DU ROLLOUT : {self.rollout_message}")
        parts.append(
            f"VERSION CANARY : {self.canary_version or 'inconnue'} "
            f"(image {self.canary_image or 'inconnue'}, hash {self.canary_hash or '?'})"
        )
        parts.append(f"VERSION STABLE : hash {self.stable_hash or '?'}")
        if self.analysis_run:
            parts.append(
                f"ANALYSISRUN : {self.analysis_run} (phase {self.analysis_phase})"
            )
        if self.analysis_message:
            parts.append(f"MESSAGE DE L'ANALYSE : {self.analysis_message}")
        for m in self.metrics:
            parts.append(
                f"METRIQUE {m.name} : phase={m.phase}, derniere mesure={m.raw_value} "
                f"(soit {_fmt(m.measured, m.threshold)}), condition={m.condition} "
                f"(seuil {_threshold(m)}), echecs={m.failed}, "
                f"limite d'echecs={m.failure_limit}, erreurs={m.errors}"
            )
        parts.append(
            f"COMMIT SYNCHRONISE PAR ARGO CD : {self.revision or 'inconnu'} "
            f"(application {self.argocd_app or 'inconnue'})"
        )
        if self.errors:
            parts.append("ERREURS DE COLLECTE : " + "; ".join(self.errors))
        return "\n".join(parts)


# ---------------------------------------------------------------------------
# Lecture des champs structurés
# ---------------------------------------------------------------------------
def parse_condition(condition: Optional[str]) -> Tuple[Optional[str], Optional[float]]:
    """`result[0] >= 0.95` -> (">=", 0.95). (None, None) si la forme diffère."""
    if not condition:
        return None, None
    match = _CONDITION.match(condition)
    if not match:
        return None, None
    return match.group(1), float(match.group(2))


def parse_measurement(value: Optional[str]) -> Optional[float]:
    """La première valeur d'une mesure Prometheus.

    Argo Rollouts enregistre un vecteur sous la forme `[0.42]` (ou
    `[0.42 0.1]`), un scalaire sous la forme `0.42`. Une valeur illisible
    (vide, `NaN` mis à part) donne None : on ne fabrique pas de chiffre.
    """
    if value is None:
        return None
    text = str(value).strip().strip("[]").replace(",", " ").split()
    if not text:
        return None
    try:
        return float(text[0])
    except ValueError:
        return None


def metric_results(analysis_run: Dict[str, Any]) -> List[MetricResult]:
    """Le résultat de chaque métrique d'un AnalysisRun, avec sa condition."""
    specs = {
        m.get("name"): m for m in (analysis_run.get("spec") or {}).get("metrics", [])
    }
    results = []
    for res in (analysis_run.get("status") or {}).get("metricResults", []) or []:
        name = res.get("name", "?")
        spec = specs.get(name, {})
        condition = spec.get("successCondition")
        operator, threshold = parse_condition(condition)
        measurements = res.get("measurements") or []
        last = measurements[-1] if measurements else {}
        raw = last.get("value")
        limit = spec.get("failureLimit")
        results.append(
            MetricResult(
                name=name,
                phase=res.get("phase", "?"),
                measured=parse_measurement(raw),
                raw_value=raw,
                condition=condition,
                operator=operator,
                threshold=threshold,
                failed=int(res.get("failed") or 0),
                errors=int(res.get("error") or res.get("consecutiveError") or 0),
                failure_limit=int(limit) if limit is not None else None,
                message=res.get("message"),
            )
        )
    return results


def pick_analysis_run(
    analysis_runs: List[Dict[str, Any]], rollout: str, canary_hash: Optional[str]
) -> Optional[Dict[str, Any]]:
    """L'AnalysisRun du canary retiré.

    On garde ceux qui appartiennent au Rollout. Si le hash du canary est
    connu, SEUL un AnalysisRun de ce hash convient : se rabattre sur le plus
    récent ferait juger la version retirée sur l'analyse d'une autre version
    (abandon manuel avant toute analyse, AnalysisRun purgé). Sans hash connu,
    le plus récent.
    """
    owned = [
        ar
        for ar in analysis_runs
        if any(
            ref.get("kind") == "Rollout" and ref.get("name") == rollout
            for ref in (ar.get("metadata") or {}).get("ownerReferences", []) or []
        )
    ]
    owned.sort(key=lambda ar: (ar.get("metadata") or {}).get("creationTimestamp") or "")
    if canary_hash:
        same = [
            ar
            for ar in owned
            if ((ar.get("metadata") or {}).get("labels") or {}).get(POD_HASH_LABEL)
            == canary_hash
        ]
        return same[-1] if same else None
    return owned[-1] if owned else None


def _env(container: Dict[str, Any], name: str) -> Optional[str]:
    for env in container.get("env") or []:
        if env.get("name") == name:
            return env.get("value")
    return None


def fill_from_rollout(ctx: CanaryContext, rollout: Dict[str, Any]) -> None:
    status = rollout.get("status") or {}
    ctx.rollout_phase = status.get("phase")
    ctx.rollout_message = status.get("message")
    ctx.canary_hash = status.get("currentPodHash")
    ctx.stable_hash = status.get("stableRS")
    containers = (
        ((rollout.get("spec") or {}).get("template") or {}).get("spec") or {}
    ).get("containers") or []
    if containers:
        ctx.canary_image = containers[0].get("image")
        ctx.canary_version = _env(containers[0], "APP_VERSION")
    tracking = ((rollout.get("metadata") or {}).get("annotations") or {}).get(
        ARGOCD_TRACKING_ANNOTATION
    )
    if tracking:
        # "orders-api:argoproj.io/Rollout:orders/orders-api" -> "orders-api"
        ctx.argocd_app = tracking.split(":", 1)[0] or None


def fill_from_analysis_run(ctx: CanaryContext, analysis_run: Dict[str, Any]) -> None:
    ctx.analysis_run = (analysis_run.get("metadata") or {}).get("name")
    status = analysis_run.get("status") or {}
    ctx.analysis_phase = status.get("phase")
    ctx.analysis_message = status.get("message")
    ctx.metrics = metric_results(analysis_run)


def fill_from_application(ctx: CanaryContext, application: Dict[str, Any]) -> None:
    status = application.get("status") or {}
    ctx.revision = (status.get("sync") or {}).get("revision") or (
        ((status.get("operationState") or {}).get("syncResult") or {}).get("revision")
    )


# ---------------------------------------------------------------------------
# Verdict
# ---------------------------------------------------------------------------
def _fmt(value: Optional[float], threshold: Optional[float]) -> str:
    """0.0 -> "0 % (0)" quand le seuil est un ratio, sinon la valeur seule."""
    if value is None:
        return "valeur illisible"
    number = f"{value:g}"
    if threshold is not None and 0 < threshold <= 1 and 0 <= value <= 1:
        return f"{value * 100:.1f} % ({number})"
    return number


def _threshold(m: MetricResult) -> str:
    if m.operator is None or m.threshold is None:
        return f"la condition « {m.condition} »"
    return f"{m.operator} {_fmt(m.threshold, m.threshold)}"


NO_REMEDIATION = (
    "Aucune correction automatique : Argo Rollouts a déjà retiré le canary et "
    "le trafic est servi par la version stable."
)


def diagnose_canary(ctx: CanaryContext) -> Verdict:
    """Le verdict déterministe d'un canary abandonné.

    Par ordre de certitude :
      1. une métrique en `Failed` : la version a été mesurée, et refusée ;
      2. une métrique en `Error` : la mesure n'a pas pu être faite
         (Prometheus injoignable, requête vide), la version n'est pas jugée ;
      3. rien de tout cela : abandon sans analyse lisible (abandon manuel,
         AnalysisRun supprimé), dit tel quel.
    """
    commit = ctx.short_revision or "inconnu"
    version = ctx.canary_version or ctx.canary_image or "la nouvelle version"
    failed = [m for m in ctx.metrics if m.phase == "Failed"]
    errored = [m for m in ctx.metrics if m.phase == "Error"]

    if failed:
        # La métrique que cite le message de l'AnalysisRun d'abord : c'est
        # celle qui a fait échouer l'analyse, quel que soit l'ordre.
        cited = [f for f in failed if f'"{f.name}"' in (ctx.analysis_message or "")]
        m = (cited or failed)[0]
        limit = f", limite {m.failure_limit}" if m.failure_limit is not None else ""
        return Verdict(
            code="CanaryAnalysisFailed",
            cause=(
                f"Argo Rollouts a retiré le canary {version} : la métrique "
                f"{m.name} a mesuré {_fmt(m.measured, m.threshold)} alors que "
                f"l'analyse exige {_threshold(m)} ({m.failed} mesures en "
                f"échec{limit}). Dernier commit synchronisé par Argo CD : {commit}."
            ),
            evidence=(
                f"AnalysisRun {ctx.analysis_run}: {m.name}={m.raw_value} "
                f"(successCondition {m.condition}), failed={m.failed}"
                + (
                    f" > failureLimit={m.failure_limit}"
                    if m.failure_limit is not None and m.failed > m.failure_limit
                    else ""
                )
                + f"; commit Argo CD {commit}"
            ),
            recommended_action=(
                f"{NO_REMEDIATION} Corriger la version dans Git ("
                + (f"revert du commit {commit} ou " if ctx.short_revision else "")
                + "nouveau commit), puis laisser Argo CD synchroniser."
            ),
            confidence="high",
        )

    if errored:
        m = errored[0]
        return Verdict(
            code="CanaryAnalysisError",
            cause=(
                f"Argo Rollouts a retiré le canary {version} sans pouvoir le "
                f"mesurer : la métrique {m.name} est en erreur ({m.errors} "
                "erreurs). La version n'a pas été jugée mauvaise, la mesure a "
                f"échoué. Dernier commit synchronisé par Argo CD : {commit}."
            ),
            evidence=(
                f"AnalysisRun {ctx.analysis_run}: {m.name} phase=Error, "
                f"erreurs={m.errors}, message={m.message}"
            ),
            recommended_action=(
                f"{NO_REMEDIATION} Vérifier que Prometheus répond et que la "
                "requête d'analyse renvoie une valeur, puis relancer le "
                "déploiement."
            ),
            confidence="medium",
        )

    return Verdict(
        code="CanaryAborted",
        cause=(
            f"Le canary {version} a été abandonné sans métrique en échec "
            "lisible (abandon manuel ou AnalysisRun introuvable). "
            f"Dernier commit synchronisé par Argo CD : {commit}."
        ),
        evidence=(
            f"rollout phase={ctx.rollout_phase}, message={ctx.rollout_message}, "
            f"analysisRun={ctx.analysis_run or 'aucun'}"
        ),
        recommended_action=(
            f"{NO_REMEDIATION} Lire `kubectl argo rollouts get rollout "
            f"{ctx.rollout} -n {ctx.namespace}` pour savoir qui a abandonné."
        ),
        confidence="medium",
    )


def format_canary_constraint(ctx: CanaryContext) -> str:
    """Ce que la rédaction du LLM doit citer, en plus du verdict."""
    return (
        "CONTRAINTE CANARY : cite la valeur mesuree en pourcentage, le seuil en "
        f"pourcentage et le commit {ctx.short_revision or 'inconnu'}, tels "
        "qu'ecrits dans le verdict. N'invente aucune "
        "action dans le cluster : Argo Rollouts a deja retire le canary, la "
        "correction se fait dans Git."
    )


# ---------------------------------------------------------------------------
# Collecte (API Kubernetes)
# ---------------------------------------------------------------------------
async def collect_canary(custom_objects, namespace: str, rollout: str) -> CanaryContext:
    """Lit le Rollout, son AnalysisRun et l'Application Argo CD.

    Chaque lecture qui échoue est notée dans `ctx.errors` au lieu d'arrêter
    l'analyse : un verdict partiel (sans commit, par exemple) vaut mieux
    qu'aucun verdict.
    """
    ctx = CanaryContext(rollout=rollout, namespace=namespace)
    if custom_objects is None:
        ctx.errors.append("client Kubernetes non initialisé")
        return ctx

    try:
        ro = await custom_objects.get_namespaced_custom_object(
            ARGO_GROUP, ARGO_VERSION, namespace, "rollouts", rollout
        )
        fill_from_rollout(ctx, ro)
    except Exception as exc:  # noqa: BLE001
        ctx.errors.append(f"lecture du Rollout : {exc}")

    try:
        runs = await custom_objects.list_namespaced_custom_object(
            ARGO_GROUP, ARGO_VERSION, namespace, "analysisruns"
        )
        ar = pick_analysis_run(runs.get("items", []), rollout, ctx.canary_hash)
        if ar is not None:
            fill_from_analysis_run(ctx, ar)
        else:
            ctx.errors.append("aucun AnalysisRun pour ce Rollout")
    except Exception as exc:  # noqa: BLE001
        ctx.errors.append(f"lecture des AnalysisRuns : {exc}")

    if ctx.argocd_app:
        try:
            app = await custom_objects.get_namespaced_custom_object(
                ARGO_GROUP, ARGO_VERSION, ARGOCD_NAMESPACE, "applications", ctx.argocd_app
            )
            fill_from_application(ctx, app)
        except Exception as exc:  # noqa: BLE001
            ctx.errors.append(f"lecture de l'Application Argo CD : {exc}")
    else:
        ctx.errors.append("Rollout sans annotation de suivi Argo CD")

    return ctx
