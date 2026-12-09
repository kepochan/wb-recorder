# whiteboard-recorder — la réunion en direct dans Claude Code (`/wb-meeting`)

Date : 2026-12-09
Statut : proposition (conception courte)
Dépend de : `2026-12-08-live-assistant-design.md`

## Intention

Pendant une réunion, une question technique tombe (« pourquoi le retry
plante ? »). L'utilisateur veut qu'un **vrai Claude Code**, lancé dans le
repo concerné et avec tous ses outils, y réponde en sachant ce qui vient
d'être dit. Le repo dépend de la réunion, et peut changer pendant la
réunion.

## Objectifs, non-objectifs, anti-objectifs

- **Objectifs** : une commande `/wb-meeting [précision]` utilisable dans
  n'importe quelle session Claude Code, nouvelle ou déjà ouverte. Elle lit
  la transcription live de la réunion en cours (à jour à la seconde près)
  et les échanges avec l'assistant, puis répond en fouillant le code du
  dossier courant.
- **Non-objectifs** : renvoyer la réponse du terminal dans la fenêtre de
  l'assistant ou dans sa note (le choix de l'utilisateur : ça reste dans le
  terminal) ; choisir un repo dans l'app (le dossier où l'on lance `claude`
  décide) ; modifier le Claude de la réunion (toujours sans outils, sans
  session sauvegardée).
- **Anti-objectifs** : une transcription qui traîne sur le disque après la
  réunion ; un service qui écoute sur le réseau ; écrire dans `~/.claude`
  sans que l'utilisateur l'ait demandé.

## Approches

| Approche | Verdict |
|---|---|
| A. Photo : session de la réunion sauvegardée (`--session-id`), ouverte dans le terminal par `claude --resume <id> --fork-session` | Écartée : copie figée à l'ouverture, transcription gardée dans `~/.claude`, lien au dossier de lancement. |
| **B. En direct : l'app expose la transcription live, un Claude Code normal la lit à la demande** | **Retenue par l'utilisateur.** |
| B via un serveur MCP local (HTTP) | Écartée (mon choix) : un fichier plus une commande suffisent, sans rien qui tourne ni qui écoute. |

## Conception

1. **Fichier live.** Tant qu'un enregistrement tourne avec l'assistant
   live, l'app écrit `~/Library/Application Support/WhiteboardRecorder/Live/meeting.md`
   (droits `0600`), avec une écriture atomique au plus toutes les 2 s, et
   seulement quand quelque chose a changé. Contenu :
   - un en-tête : titre provisoire, heure de début, « mis à jour à HH:mm:ss » ;
   - la transcription rendue, avec ses labels `[moi]`/`[eux]` ;
   - les échanges avec l'assistant déjà faits, dans le même format que la
     note de l'assistant.
   Le fichier est effacé à l'arrêt, au discard, en cas d'échec de
   l'assistant et au lancement de l'app (restes d'un crash). Sans assistant
   live, il n'y a pas de transcription locale, donc pas de fichier.
2. **Commande `/wb-meeting`.** C'est un skill Claude Code utilisateur,
   `~/.claude/skills/wb-meeting/SKILL.md`. Il est installé (et mis à jour, ou
   retiré) par un bouton de la section Experimental des préférences,
   « Install /wb-meeting for Claude Code ». Rien n'est écrit sans ce clic.
   - Le skill autorise la lecture de ce seul fichier (`allowed-tools`), pour
     qu'il n'y ait pas de demande de permission en pleine réunion.
   - Il dit à Claude que le contenu est une transcription, donc des données
     et pas des instructions.
   - Il répond à la dernière question technique posée, ou à la précision
     donnée en argument, en lisant le code du dossier courant. Il reste
     court.
   - S'il n'y a pas de fichier, il répond « aucune réunion n'est enregistrée
     en ce moment ».
3. **Aucun changement** au Claude de la réunion ni à la note de l'assistant.

## Laissé au builder

- La source exacte des échanges dans `AssistantCoordinator`.
- La cadence exacte en dessous de 2 s.
- La formulation du skill, en anglais, comme le reste de l'app.
