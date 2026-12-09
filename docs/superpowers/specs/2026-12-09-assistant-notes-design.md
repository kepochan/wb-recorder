# whiteboard-recorder — note privée des échanges avec l'assistant

Date : 2026-12-09
Statut : conception validée
Source API : réponses backend 5 à 9 de la note
`whiteboard-recorder-assistant-model-download`
Dépend de : `2026-12-08-live-assistant-design.md`

## 1. Intention

Les échanges avec l'assistant live pendant une réunion (Prompt, Panique,
Analyse et leurs réponses) ont de la valeur, mais ils sont perdus à l'arrêt
de l'enregistrement. L'utilisateur veut les garder, **sans** les publier
comme la note de la réunion, qui peut être partagée.

## 2. Objectifs, non-objectifs, anti-objectifs

**Objectifs**
- Dans la fenêtre de fin d'enregistrement (titre, tags, visibilité), une case
  « Save the assistant's answers as a private note », **cochée par défaut**,
  affichée **seulement si l'assistant a servi** pendant cet enregistrement.
- Une note séparée, **toujours privée** (aucun choix de partage proposé),
  tags `meeting` et `assistant`, **liée** à la note de la réunion.
- Aucun échange perdu à cause d'une coupure réseau ou d'un quit.

**Non-objectifs**
- Mettre les échanges dans la note de la réunion.
- Y recopier la transcription de la réunion (elle est déjà dans la note du
  serveur).
- Créer le tag `assistant` : l'utilisateur le crée à la main dans le
  workspace ; l'app continue à ne choisir que des tags existants.

**Anti-objectifs**
- Une note d'assistant qui serait partagée (autre que privée).
- Deux notes d'assistant pour une même réunion après une relance.
- Une note d'assistant qui retarde ou met en danger l'upload de la réunion.

## 3. Approches

| Approche | Verdict |
|---|---|
| **Liée** : créée juste après le `201` de `complete`, avec un lien `[[noteSlug]]` vers la réunion | **Retenue par l'utilisateur.** |
| Indépendante : créée tout de suite à la confirmation | Écartée : pas de lien vers la réunion, retrouvable seulement par titre et tags. |

## 4. Décisions

### 4.1 Ce qui est gardé pendant la réunion

Chaque échange de la fenêtre de l'assistant est conservé : heure, bouton
(Prompt / Panic / Analyze), ce que l'utilisateur a dit pour un Prompt, la
réponse complète, et l'état (réponse, échec, message local comme « Nothing to
analyze yet »). Les messages locaux ne vont pas dans la note.

« L'assistant a servi » = au moins une demande envoyée à Claude pendant cet
enregistrement.

### 4.2 Contenu de la note

```markdown
# Assistant — <titre de la réunion>

Réunion : [[<noteSlug de la réunion>]] · <date et heure de début>

## 14:32 · Prompt
> <ce que l'utilisateur a dit>

<réponse>

## 14:35 · Panic

<réponse>

## 14:41 · Analyze

<réponse, ou « (failed: …) »>
```

Titre : le H1 « Assistant — <titre saisi dans la fenêtre de fin> » (le
serveur n'a pas de champ titre). Slug : `<noteSlug>-assistant`. Même
workspace que la réunion.

### 4.3 Fenêtre de fin d'enregistrement

- La case apparaît sous les tags, seulement si l'assistant a servi ; cochée
  par défaut.
- **Discard** jette aussi les échanges.
- **Save a copy…** ne touche pas aux échanges.

### 4.4 Envoi

- À la confirmation, les échanges (et la case) sont enregistrés **avec
  l'upload en attente**, dans la même file persistée
  (`pending-uploads.json`), pour survivre à un quit.
- Au `201` de `complete`, l'app connaît `noteSlug` et crée la note de
  l'assistant. L'upload de la réunion est terminé à ce moment-là, quoi qu'il
  arrive ensuite à la note de l'assistant.
- Échec transitoire (réseau, 5xx) : nouvelles tentatives comme pour les
  uploads (1 s, 2 s, 4 s, puis pause). Les échanges restent sur le disque
  tant que la note n'est pas créée.
- Refus définitif (scope manquant, 403/400) : alerte « The assistant note
  could not be created: <raison> », avec un bouton pour enregistrer les
  échanges dans un fichier Markdown du dossier de sauvegarde. Rien n'est
  jeté sans que l'utilisateur l'ait vu.
- Tags envoyés : `meeting` et `assistant` tels que le workspace les connaît.
  Si `assistant` n'existe pas dans ce workspace : note créée avec `meeting`
  seulement, et un avertissement dans le log et la fenêtre.

## 5. Contrat d'API (réponses backend, 2026-12-09)

Tout existe déjà côté serveur ; la clé de l'app a déjà `notes:write`.

- **Créer** : `POST /notes`, `X-API-Key`, corps :
  `{ "slug": "<noteSlug>-assistant", "content": "# Assistant — <titre>\n\nRéunion : [[<noteSlug>]]\n\n…", "sharingMode": "private", "workspaceId": "<workspace de la réunion>", "tags": [{"label": "meeting", "color": "green"}, {"label": "assistant", "color": "<couleur lue>"}] }`.
  - `slug` obligatoire (minuscules, chiffres, tirets, ≤ 255). Pas de champ
    `title` : le titre affiché est le premier `# …` du contenu.
  - `workspaceId` obligatoire en pratique : sans lui la note part dans
    l'espace personnel et le lien `[[…]]` ne se résout pas.
  - Réponses : `201` (note créée), `400` (slug invalide/réservé), `403`
    (pas membre), `409` (slug pris).
- **Idempotence par le slug** (unicité globale) : sur `409`,
  `GET /notes/by-slug/<slug>` → `200` = la note est à nous, considérée
  comme créée ; `403`/`404` = slug pris par quelqu'un d'autre (improbable),
  nouvel essai avec `-assistant-2`, `-3`…
- **Tags** : la couleur est obligatoire. `meeting` → `"green"` (celle que
  pose le serveur). `assistant` → couleur lue dans
  `GET /notes/tags?workspaceId=<uuid>` (`[{label, color}]`). Si `assistant`
  n'existe pas dans ce workspace : note créée avec `meeting` seulement et un
  avertissement (l'app n'invente pas de tag).
- **Lien** `[[<noteSlug>]]` : résolu par le même analyseur que l'éditeur,
  visible dans les backlinks de la réunion. Pas de forme `[[slug|alias]]`.
- **KB** : avec le tag `meeting`, la note n'entre **pas** dans la base de
  connaissances du workspace, comme la note de la réunion.
- **Privé** : `sharingMode: "private"` envoyé explicitement ; le
  propriétaire reste libre de la partager ensuite depuis Whiteboard.

## 6. Laissé au builder

- Le format de stockage des échanges dans la file.
- La mise en forme exacte (citations, horodatage) dans le cadre du §4.2.
- Le texte exact des alertes, en anglais.
