# whiteboard-recorder — assistant live

Date : 2026-12-08
Statut : conception validée
Source : session de brainstorming du 2026-11-25 au 2026-12-08, et les tests
jetables qui l'ont accompagnée (chiffres ci-dessous, mesurés sur un MacBook M4
Pro 48 Go, macOS 26.5).

## 1. Intention

Pendant une réunion, l'utilisateur veut un assistant qui connaît tout ce qui
s'est dit et l'aide **à la demande** : répondre à une question qu'il formule à
voix haute, lui souffler une phrase intelligente quand il sèche, analyser ce que
l'interlocuteur vient de dire.

Les réunions mélangent français, anglais et japonais, parfois dans la même
phrase (équipe métisse). C'est la contrainte qui a guidé le choix du modèle de
transcription.

L'enregistrement envoyé à Whiteboard ne change pas : la transcription live est
un flux **en plus**, local, éphémère.

## 2. Objectifs, non-objectifs, anti-objectifs

**Objectifs**
- Transcription live locale (pas de cloud), gratuite, multilingue native,
  sans découpage du son par nous.
- Une fenêtre avec trois boutons — Prompt, Panique, Analyse — qui interrogent
  un LLM avec tout l'historique de la réunion.
- Réponses affichées au fil de l'eau ; premiers mots de Panique en ~2–3 s.
- Mémoire bornée sur une réunion d'une heure et plus.

**Non-objectifs (v1)**
- Mot-clé vocal (le LLM devine début et fin d'un prompt) — plus tard peut-être.
- Diarisation par la voix. On distingue seulement « moi » / « eux » par la
  source audio (§4.3).
- Conserver la transcription live après la réunion : la transcription officielle
  reste celle du serveur.
- Exclure la fenêtre du partage d'écran : l'utilisateur la pose sur son second
  écran, non partagé.
- Remplacer l'envoi à Whiteboard ou toucher à l'enregistrement.

**Anti-objectifs** (ce qui serait un échec même si « ça marche »)
- Un modèle qui francise l'anglais glissé dans une phrase française
  (« Niou, niou, tu quittes Enterprise » au lieu de « New to GitHub
  Enterprise »). C'est ce qui a éliminé Qwen3-ASR et l'export ExecuTorch publié.
- Une mémoire qui grossit avec la durée de la réunion. L'utilisateur a refusé
  d'avancer tant qu'une fuite existait.
- Un assistant qui parle sans qu'on lui demande.
- Tout ce qui peut faire perdre ou abîmer l'enregistrement : l'assistant est
  secondaire, l'enregistrement reste prioritaire.

## 3. Approches considérées

### 3.1 Modèle de transcription

| Modèle | Verdict |
|---|---|
| **Voxtral Realtime 4B (Mistral, Apache 2.0)**, 8 bits | **Retenu.** 7/7 sur les passages anglais d'un extrait FR/EN ; streaming natif ; tient le direct. |
| Qwen3-ASR 1.7B | Écarté : une seule langue par fenêtre de 30 s, l'anglais est francisé (2/7). |
| Nemotron 3.5 ASR | Écarté : conditionné sur une langue à la fois ; licence floue. |
| Whisper / WhisperKit | Écarté : pas de streaming natif, une langue par tranche de 30 s ; hallucine sur le silence (« Sous-titrage ST' 501 » côté serveur). |
| Kyutai, Parakeet, Canary, SenseVoice, STT Apple | Écartés : pas de japonais, pas de français, ou une langue fixée. |

### 3.2 Moteur pour Voxtral

| Moteur | Verdict |
|---|---|
| **A. Processus Python à côté de l'app (mlx-audio + 2 correctifs)** | **Retenu par l'utilisateur pour la v1.** Déjà mesuré ; rapide à construire. |
| B. Tout en Swift avec MLX Swift (portage de Voxtral) | Plus tard si l'assistant le mérite. Un seul processus, mais un portage de >1 000 lignes avec risque numérique. |
| C. ExecuTorch (runner C++ Metal) | Écarté : le seul export publié par Mistral (mars 2026) plafonne à 4 096 tokens (~5,5 min) puis s'arrête sans prévenir, et transcrit mal l'anglais (3/7). Un export maison avec ring buffer n'est possible qu'en bf16 sur Metal (trop lourd/lent) ou fpa4w (même dégradation). |

### 3.3 LLM

Claude, au choix dans les préférences :
- **Claude sur la machine** : un processus `claude -p` (Claude Code, abonnement de
  l'utilisateur) **ouvert pendant toute la réunion**, en `stream-json` dans les
  deux sens. Mesuré : 1,9 s pour démarrer et recevoir la transcription ; Panique
  2,5 s au premier mot, 3,3 s complète ; Analyse 2,3 s / 5,6 s (Opus 5.5).
- **Claude via l'API** : même comportement, clé API dans les préférences.

Les quotas de l'abonnement ne sont pas un souci pour l'utilisateur.

## 4. Décisions

### 4.1 Transcription (mesurée)

- Modèle : Voxtral-Mini-4B-Realtime-2602, quantifié **8 bits affine, group size
  64** (via `mlx_audio.convert -q --q-bits 8 --q-group-size 64` depuis la version
  fp16 de mlx-community). 4,4 Go sur disque.
- `transcription_delay_ms = 1200`.
- Fenêtre glissante du décodeur réduite à **2 048 tokens** (au lieu de 8 192) :
  `decoder.config.sliding_window` et `attention.sliding_window` de chaque couche.
  Score anglais 7/7 avec ce réglage.
- Son envoyé au modèle : mono 16 kHz float32, blocs de 100 ms, le **mélange**
  micro + son système (un seul flux : la marge de calcul ne permet pas deux
  instances de Voxtral).
- Mesures sur 10 min de son, avec les deux correctifs : mémoire MLX plate à
  5,56 Go dès la 3e minute, empreinte du processus plate à ~6,17 Go, 32 s de
  calcul par minute de son (≈ 1,85× le temps réel), constant.

### 4.2 Les deux correctifs mémoire de mlx-audio (obligatoires)

Sans eux, l'empreinte grossit de ~0,23 Go par minute de son.

1. `StreamingMel.append` fait `np.concatenate` sur un tampon de son brut que rien
   ne coupe (`trim()` existe mais n'est jamais appelé) : tout l'historique est
   recopié à chaque bloc. Correctif : après chaque `append`, appeler
   `trim(_next_k * hop_length - pad_size - window_size)`.
2. `VoxtralStreamingSession._adapter_frames` garde toutes les sorties de
   l'encodeur et re-concatène tout l'historique toutes les 8 pièces. Correctif :
   dans `_adapter_at(pos)`, jeter les pièces entièrement avant `pos` en tenant un
   décalage `_adapter_base`, que `_n_adapter()` ajoute à son total.

Testés en monkeypatch dans les tests jetables. La façon de les livrer (patch du
paquet, sous-classe, fork épinglé) est laissée au builder ; mlx-audio doit être
**épinglé** à une version précise (tests faits avec mlx-audio 0.6.8, mlx 0.32.5).

### 4.3 « Moi » / « eux »

- L'aggregate device expose les buffers du micro d'abord, puis ceux du tap
  système ; `CoreAudioCapture.mix` mesure déjà un pic par source
  (`CoreAudioCapture.swift:279`).
- L'utilisateur est sur **haut-parleurs** en visio : son micro capte aussi les
  autres (écho). Comparer les deux énergies ne suffit donc pas. Règle, par
  fenêtre de 80 ms : son système actif → `[eux]` ; son système silencieux et
  micro actif → `[moi]` ; les deux silencieux → rien. Chaque passage de texte
  prend l'étiquette majoritaire sur sa durée (décalée du retard de 1,2 s).
  Les seuils « actif / silencieux » sont au builder.
- En présentiel, le son système reste silencieux : tout serait `[moi]`. Pour
  éviter ça, pas d'étiquette tant qu'aucune activité du son système n'a été vue
  dans la réunion (décision du builder sur le détail, l'Analyse ne sert qu'en
  visio).
- Le bouton Analyse ne sert qu'en visio ; l'étiquetage n'a pas besoin d'être
  parfait au mot près.

### 4.4 Les boutons

Tous envoient au LLM l'historique complet de la réunion (étiqueté) plus :

| Bouton | Ce qui est envoyé en plus | Ce qui est attendu |
|---|---|---|
| **Prompt** | 1er clic = début, 2e clic = fin. Le texte transcrit entre les deux, après une attente de ~1,5 s (retard du modèle) au 2e clic. L'utilisateur ne s'adresse pas forcément à l'IA (il peut parler à son interlocuteur ou penser tout haut) : le LLM devine l'intention. | Une réponse qui tient compte de toute la réunion. |
| **Panique** | La dernière minute d'échange. | **Une** phrase intelligente à dire, dans la langue parlée à ce moment-là. Vite. |
| **Analyse** | Le dernier passage `[eux]` s'il y en a un, et les 3 dernières minutes d'échange. Sans passage `[eux]` (seul, ou en présentiel), seulement les 3 dernières minutes. | Une analyse courte de ce que les autres viennent de dire, ou à défaut des dernières minutes, dans la langue de travail de l'utilisateur. |

Une heure de réunion ≈ 15 000 tokens : on envoie tout, sans résumé. Avec
« Claude sur la machine », la session reste ouverte : la transcription est
ajoutée au fil des demandes, elle n'est pas renvoyée à chaque fois.

### 4.5 Fenêtre et réglages

- Une fenêtre déplaçable (l'utilisateur la met sur son écran non partagé), avec
  les trois boutons en haut et les réponses en dessous, horodatées, au fil de
  l'eau, conservées pendant la réunion.
- Préférences : section **« Expérimental »**, interrupteur « Assistant live »
  **désactivé par défaut** ; choix « Claude sur la machine » / « Claude via
  l'API » (+ clé API) ; langue des analyses (français par défaut).
- Utilisateur visé : l'auteur seul, sur M4 Pro 48 Go. Les coéquipiers peuvent
  l'activer par curiosité, à leurs risques : pas de vérification du matériel,
  un simple avertissement (« ~6 Go de mémoire, Apple Silicon récent ») suffit.
  En revanche, l'assistant ne doit jamais mettre l'enregistrement en danger, sur
  aucune machine : si la transcription prend du retard, c'est elle qui lâche du
  son, jamais l'enregistrement.
- L'assistant démarre avec l'enregistrement quand l'interrupteur est actif et
  s'arrête avec lui. Il mobilise ~6,2 Go de mémoire et une bonne part du GPU.
- Le modèle (4,4 Go) n'est pas dans l'app : téléchargé à la première activation,
  **depuis le serveur Whiteboard**. Ça demande côté backend un fichier ou un
  endpoint de téléchargement (à convenir avec l'agent backend, comme pour
  l'upload repris). Le modèle est une version modifiée de Voxtral (Apache 2.0) :
  mentionner la licence et l'attribution Mistral.

```
┌ Assistant ──────────────────────────────┐
│  [ Prompt ]   [ Panique ]   [ Analyse ]  │
│──────────────────────────────────────────│
│ 14:32 · Analyse                          │
│ Il propose une antenne au Japon pour     │
│ capter les aides NEDO ; point faible :…  │
│ 14:35 · Panique                          │
│ « On peut monter le dossier Eureka dès   │
│   demain, l'appel ouvre le 7. »          │
└──────────────────────────────────────────┘
```

## 5. Contraintes

- macOS 14.4+ (existant), Apple Silicon. Mesures faites sur M4 Pro : sur une puce
  plus faible, la marge de 1,85× peut ne pas suffire.
- Le callback CoreAudio tourne sur le thread temps réel : il n'alloue rien et ne
  bloque jamais (`CoreAudioCapture.swift:234`). Ce qu'on en tire pour
  l'assistant doit respecter la même règle.
- L'app est signée, pas notarisée. Le Python embarqué doit pouvoir s'exécuter
  dans ce contexte.
- **App Sandbox désactivé** (`Config/WhiteboardRecorder.entitlements`) : un
  processus enfant hérite du sandbox, et `claude` ne pourrait plus lire sa
  connexion dans `~/.claude`, ni le Python son runtime hors du conteneur. La
  spec d'origine (2026-09-21) le prévoyait déjà : sans App Store, il ne coûte
  rien. Les timings `claude` du §3.3 ont été mesurés depuis un terminal : à
  revérifier depuis l'app.
- La transcription est derrière une interface (moteur interchangeable) : le
  test FR/JA n'a pas eu lieu et pourrait rouvrir le choix du modèle (§7).
- « Claude sur la machine » suppose Claude Code installé et connecté.
  Lancement mesuré avec : `claude -p --input-format stream-json --output-format
  stream-json --verbose --include-partial-messages --tools "" --strict-mcp-config
  --setting-sources "" --no-session-persistence --system-prompt <consigne>`
  (`--no-session-persistence` : la transcription de la réunion n'est pas
  enregistrée dans `~/.claude/projects` ni proposée par `claude --resume`).

## 6. Laissé au builder

- Comment embarquer ou installer le Python (dans le bundle, ou téléchargé avec le
  modèle à la première activation) et le protocole entre l'app et le processus
  Python (stdin/stdout, socket…).
- Comment livrer les deux correctifs mlx-audio.
- Le rééchantillonnage vers 16 kHz et le transport du son depuis le thread temps
  réel.
- Le texte exact des consignes envoyées au LLM.
- Le comportement quand le processus Python ou `claude` meurt en pleine réunion
  (à condition de ne jamais toucher à l'enregistrement).

## 7. Ouvert

- **Japonais** : aucun test FR/JA encore, faute d'enregistrement. À refaire dès
  que l'utilisateur en a un ; si Voxtral échoue, le choix du modèle est rouvert.
- Une réunion d'une heure complète avec les deux correctifs n'a pas été jouée
  (10 min plates, 30 min avec le premier correctif seul).
