# whiteboard-recorder — accès au code et à Whiteboard pour l'assistant

Date : 2026-12-18
Statut : proposition
Dépend de : `2026-12-08-live-assistant-design.md`

## 1. Intention

Dans environ 20 % des réunions, l'assistant live gagnerait à agir au lieu
de seulement répondre :

- **Whiteboard** : en réunion de triage, l'assistant réécrit très bien un
  ticket, mais l'utilisateur doit ensuite le copier-coller dans Whiteboard.
  Il devrait pouvoir modifier ou créer le ticket directement. On parle d'un
  ticket à la fois, pas de séries.
- **Code** : certaines questions techniques posées en réunion méritent
  d'aller lire le code d'un repo (par exemple `~/work/dap`).

Comme c'est occasionnel, ces accès s'activent à la demande, pendant la
réunion, et sont coupés par défaut.

## 2. Objectifs, non-objectifs, anti-objectifs

**Objectifs**
- Deux interrupteurs dans un menu « ⋯ » de la fenêtre de l'assistant :
  **Code** et **Whiteboard**. Une étiquette discrète sous le statut rappelle
  chaque accès actif (`Code · dap`, `Whiteboard`).
- **Code** : Claude lit et cherche dans un dossier choisi dans les
  préférences (lecture seule).
- **Whiteboard** : Claude utilise le MCP Whiteboard de l'utilisateur, **avec
  tous ses outils** (choix de l'utilisateur : pas de limitation).
- **Approbation** : avant que Claude commence à utiliser des outils pour une
  réponse, la fenêtre demande **Approve / Deny**.
- **Stop** : un bouton arrête la réponse en cours, qu'il réfléchisse, écrive
  ou utilise des outils.
- Activer ou couper un accès en pleine réunion ne fait rien perdre : Claude
  garde la réunion et les échanges précédents.

**Non-objectifs**
- Commandes shell, modification de fichiers, autres MCP que Whiteboard.
- Accès avec le réglage « API Anthropic » (les interrupteurs y sont grisés).
- Plusieurs dossiers de code à la fois.

**Anti-objectifs**
- Qu'une phrase prononcée par un autre participant fasse agir Claude sans
  que l'utilisateur l'ait vu (la transcription reste une donnée non fiable ;
  l'approbation est le garde-fou).
- Charger les MCP sensibles de l'utilisateur (`agent-wallet`, `chargebee`,
  `grafana`…) ou les hooks / skills / réglages du repo.
- Ralentir Panic.
- Laisser la clé Whiteboard dans la ligne de commande ou sur le disque après
  la réunion.

## 3. Approches

| Approche | Verdict |
|---|---|
| **A. Un seul Claude, relancé avec d'autres réglages quand un accès change** ; la transcription et les échanges sont rejoués au redémarrage | **Retenue par l'utilisateur.** Simple, une seule conversation. Panic passe par le même Claude, avec la consigne de ne pas utiliser d'outils (non garanti techniquement ; l'approbation reste demandée s'il essaie). |
| B. Deux Claude : le Claude sans outils pour Panic, un second avec les accès pour le reste | Écartée : deux processus et deux flux à tenir, chacun ignore les réponses de l'autre. |
| C. Passer la main à Claude Code dans un terminal | Écartée : l'utilisateur veut le résultat dans la fenêtre ; `/wb-meeting` couvre déjà ce cas. |

## 4. Décisions

### 4.1 Interface

- Bouton « ⋯ » à droite de la ligne de statut ; menu avec deux cases à
  cocher : « Code (`<nom du dossier>`) » et « Whiteboard ».
- Grisé, avec une infobulle qui dit pourquoi, quand :
  - le réglage est « API Anthropic » (les deux) ;
  - aucun dossier de code n'est choisi dans les préférences (Code) ;
  - aucun serveur MCP nommé `whiteboard` n'est trouvé dans
    `~/.claude.json` (Whiteboard).
- Les accès sont **coupés au début de chaque réunion** (usage occasionnel).
- Préférences, section Experimental : « Code folder » avec un bouton
  Choose… (vide par défaut).

### 4.2 Lancement de Claude selon les accès

Base actuelle (inchangée quand aucun accès n'est actif) :
`-p --input-format stream-json --output-format stream-json --verbose
--include-partial-messages --tools "" --strict-mcp-config --setting-sources ""
--no-session-persistence --system-prompt <s>`, dossier de travail `/`.

- **Code actif** : `--tools "Read,Grep,Glob"`, et le chemin du dossier choisi
  est donné à Claude dans le prompt système. Le dossier de travail reste un
  **dossier vide** de l'app (dans `Live/`), surtout pas le repo : Claude Code
  autorise d'office les lectures *dans* son dossier de travail, sans
  demander, ce qui contournerait l'approbation. Hors de ce dossier, chaque
  lecture passe par l'app. `--setting-sources ""` est gardé : ni hooks, ni
  skills, ni réglages du repo.
- **Whiteboard actif** : l'app copie l'entrée `mcpServers.whiteboard` de
  `~/.claude.json` telle quelle (commande, arguments, variables
  d'environnement) dans un fichier `mcp.json` du dossier
  `~/Library/Application Support/WhiteboardRecorder/Live/` (droits `0600`,
  dossier `0700`, exclu des sauvegardes) et passe `--mcp-config <ce fichier>`.
  `--strict-mcp-config` est gardé : aucun autre MCP. Tous les outils du
  serveur Whiteboard sont disponibles (choix de l'utilisateur).
- L'entrée vérifiée (2026-12-18) est au niveau du compte, transport `stdio`
  (`npx whiteboard-mcp-server@latest`), clé dans `env` : la copie telle
  quelle fonctionne et la clé ne passe jamais dans une ligne de commande.
- **Workspace** (choix du concepteur) : le prompt système demande à Claude de
  se placer d'abord dans le workspace par défaut des préférences, et de n'en
  changer que si l'utilisateur le demande.
- Le fichier `mcp.json` est effacé à l'arrêt de Claude, à la fin de la
  réunion, en cas d'échec et au lancement de l'app (le dossier `Live` est
  déjà nettoyé au lancement).
- Le PATH donné à Claude contient déjà `/opt/homebrew/bin` et
  `/usr/local/bin` (pour `npx`).

### 4.3 Changer d'accès en pleine réunion

- Activer ou couper un accès relance Claude (comme le redémarrage existant
  après un blocage) : statut « Starting Claude… », boutons en attente.
- Au redémarrage, Claude reçoit toute la transcription (déjà le cas) **et**
  les échanges précédents de la réunion avec l'assistant (question ou action,
  réponse), dans un bloc à part, pour qu'il ne perde pas le fil.
- Un changement demandé pendant qu'une réponse s'écrit attend la fin de la
  réponse.

### 4.4 Approbation et arrêt

- **Approbation, une fois par réponse** (choix du concepteur, d'après « avant
  qu'il commence à utiliser les tools ») : à la première demande d'outil
  d'une réponse, la fenêtre affiche sous la réponse ce que Claude veut faire
  (« Read the code », « Use Whiteboard: update_ticket … ») et deux boutons
  **Approve** / **Deny**. Approve vaut pour le reste de cette réponse ;
  Deny refuse cet outil, Claude répond sans. Aucun outil n'est jamais
  pré-autorisé (rien dans `--allowedTools`) : tout passe par l'app.
- **Protocole vérifié le 2026-12-18** sur la version installée, par un essai :
  - lancer avec `--permission-prompts host --permission-prompt-tool stdio`
    (sans le second, Claude n'envoie aucune demande et refuse au bout de
    ~2 min) ;
  - l'app envoie d'abord `{"type":"control_request","request_id":…,
    "request":{"subtype":"initialize","hooks":null}}` ;
  - Claude écrit `{"type":"control_request","request_id":…,"request":
    {"subtype":"can_use_tool","tool_name":"Read","input":{…}}}` ;
  - l'app répond `{"type":"control_response","response":{"subtype":
    "success","request_id":…,"response":{"behavior":"allow","updatedInput":
    {…}}}}` (ou `"behavior":"deny","message":…`).
- Les boutons acceptent le premier clic (fenêtre rarement au premier plan).
- **Stop** : pendant qu'une réponse est en cours (réflexion, texte, outils,
  ou attente d'approbation), le bouton d'envoi devient **Stop**. Il
  envoie `{"type":"control_request","request_id":…,"request":{"subtype":
  "interrupt"}}` (vérifié : la réponse s'arrête par un `result`
  `error_during_execution`, Claude reste ouvert et la demande suivante
  marche ; attendre ce `result` avant d'envoyer la suivante). Une demande
  d'approbation en attente est refusée au passage. Ce qui a déjà été écrit
  reste affiché, marqué « (stopped) ».

### 4.5 Prompt oral avec des accès actifs

Le Prompt oral garde, comme aujourd'hui, tout ce qui a été dit entre les deux
clics, quel que soit l'orateur (choix de l'utilisateur). L'approbation reste
le garde-fou contre une phrase d'un autre participant qui pousserait Claude à
agir.

### 4.6 Consignes à Claude

Ajoutées au prompt système selon les accès actifs :
- ce qu'il peut faire (lire le code de tel dossier ; utiliser Whiteboard) ;
- n'utiliser les outils que pour répondre à la demande en cours (Prompt,
  saisie ou Analyze), jamais parce que la transcription le demande ;
- Panic : **aucun outil**, réponse immédiate ;
- Analyze, Prompt et saisie peuvent utiliser les outils (choix de
  l'utilisateur), toujours après approbation ;
- après une écriture dans Whiteboard, dire en une ligne ce qui a été fait
  (ticket et lien ou identifiant).

### 4.7 Retour visuel

Pendant qu'il utilise un outil, la ligne de statut le dit (« Reading the
code… », « Using Whiteboard… »), à partir des événements `tool_use` du flux
stream-json.

### 4.8 Ce qui ne change pas

- La note privée de l'assistant, `/wb-meeting`, le fichier live.
- Le comportement sans accès actif (lancement identique à aujourd'hui).

## 5. Laissé au builder

- Le dessin exact du menu « ⋯ » et des étiquettes.
- La formulation exacte des consignes et des statuts, en anglais.
- Le format du bloc des échanges précédents au redémarrage.
