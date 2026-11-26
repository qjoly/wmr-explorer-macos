# Lenovo Explorer (WMR) sur macOS

Le casque Lenovo Explorer n'a plus de support (WMR retiré de Windows 11 24H2, rien sur macOS).
Ce dépôt le fait revivre sur un Mac : un petit runtime userspace et `wmr_desk`, qui affiche le bureau
macOS sur un à trois grands écrans virtuels autour de soi, avec suivi de tête et pavage des fenêtres au clavier.

Détails techniques, état de validation et pièges : [HANDOFF.md](HANDOFF.md).

## Prérequis

- Casque branché en HDMI + USB 3 (macOS le voit comme un écran `MR` 2880×1440 à 90 Hz).
- `brew install hidapi libusb`, outils en ligne de commande Xcode.
- Permissions macOS pour l'app qui lance `wmr_desk` : Enregistrement de l'écran, Accessibilité.

## Utilisation

```bash
make all
make start      # démarre le bureau VR en arrière-plan (journal : /tmp/wmr_desk.log)
make status     # images par seconde, suivi, capteur de présence
make stop
```

Au démarrage, deux écrans virtuels (1440×900 HiDPI) apparaissent : « WMR Desk », devant soi, devient
l'écran principal (le Dock, la barre de menus et les fenêtres y passent) ; le second est à sa droite.
Le casque les affiche. En quittant, tout revient sur le casque, ou sur le moniteur s'il y en a un.
Mettre le casque recentre l'écran devant soi ; regarder vers le bas montre le clavier par les caméras.

### Avec un moniteur branché

Le bureau est là où l'on regarde : dans le casque quand il est porté, sur le moniteur sinon.

- Casque posé au lancement : rien ne bouge, le bureau reste sur le moniteur.
- Prendre le casque le rallume en 5 secondes et y amène les fenêtres.
- Le reposer rend le bureau au moniteur après 30 secondes (2 minutes si son capteur n'a rien dit).
- Chaque côté retrouve ses fenêtres où il les avait laissées.

Posé et immobile depuis 2 minutes, le casque s'éteint pour ne pas chauffer : plus de signal vidéo (sa
dalle le suit) ni de caméras. Le bureau reste utilisable par le partage d'écran. Le reprendre en main le
rallume en deux secondes, Ctrl+Alt+Cmd+R aussi. « Switch the headset off until it is picked up » dans le
menu l'éteint tout de suite ; `./build/wmr_desk ctl wake` le rallume à la main. Éteint, il reste tiède
(l'électronique est alimentée par l'USB) : seul le débrancher le refroidit tout à fait.
Les réglages (taille, nombre d'écrans, dispositions, luminosité) sont mémorisés d'un lancement à l'autre.

### Le menu : un appui bref sur Ctrl+Alt

Il s'ouvre là où l'on regarde et liste les fenêtres (la précédente est présélectionnée, comme Cmd+Tab),
les apps sans fenêtre visible, puis toutes les actions. Dès qu'on tape, il propose aussi les apps
installées qui ne tournent pas.

- Taper filtre la liste ; ↑ ↓ ou la souris choisissent ; Entrée valide ; Échap ou Ctrl+Alt ferme.
- Maj+Entrée amène la fenêtre choisie devant soi au lieu d'aller à elle.
- Le menu reste ouvert pour ce qu'on répète : taille, distance, luminosité, disposition, décor.
- Il passe devant les fenêtres libres, et la souris le rejoint dès qu'elle bouge.
- Ouvert en regardant ailleurs que les écrans, il prend le bord le plus proche et un message dit où.

### Le pointeur suit le regard

Dès que la souris bouge, le pointeur arrive sur l'écran (ou la fenêtre libre) que l'on regarde. Faire
défiler ou glisser-déposer ne le déplace pas. Une fois arrivé, il repart à la main sans être rappelé.
Se coupe dans le menu : « Pointer follows the gaze ».

Une fenêtre libre devant un écran se rejoint aussi sans regarder : le pointeur passe sur elle en entrant
dans sa surface, et retourne à l'écran en sortant par son bord. Seule devant le décor, elle se rejoint
en la regardant (même réglage coupé) ou avec Ctrl+Alt+Cmd+M.

### Fenêtres libres

Ctrl+Alt+Cmd+F sort la fenêtre active des écrans et l'accroche là où l'on regarde : au-dessus, sur le
côté… Quatre au plus. Elle reste utilisable : la regarder et bouger la souris y amène le pointeur.

- La déplacer : la regarder, maintenir Ctrl+Alt et tourner la tête, elle suit ; la souris affine ;
  relâcher la pose. Par le menu (« Move the floating window I look at »), un appui sur Ctrl+Alt la pose.
- F de nouveau en la regardant la repose sur l'écran derrière elle (ou « Put the floating window back
  on a screen » dans le menu) ; en regardant ailleurs, F l'amène là.
- Maj+↑ / Maj+↓ en la regardant change sa taille à elle.
- « The floating window I look at follows me » dans le menu la rend suiveuse : elle reste dans un coin
  du champ de vision quand on tourne la tête, et on peut toujours la regarder en face. La même entrée
  la lâche là où elle se trouve : elle reste une fenêtre libre.
- L'app s'en souvient : sa fenêtre se raccroche au même endroit à chaque lancement, jusqu'à ce qu'on la
  repose sur un écran.

### Les écrans suivent (canapé, chaise pivotante)

« Screens follow me » dans le menu : dès qu'on reste une seconde et demie sans aucun écran en vue, ils
reviennent devant soi. Le recentrage se fait en glissant, pas d'un coup.

### Les écrans restent en place

Les deux caméras du casque observent la pièce et retirent la dérive du gyroscope : plus besoin de
recentrer au fil des heures. Il faut de la lumière ; dans le noir le cap dérive de nouveau, puis se
recale quand elle revient. Se coupe dans le menu : « Drift correction by the cameras ».

### Décor

Par défaut une salle sombre. `make scenes` télécharge trois photos 360° libres (polyhaven.com) ; « Next
backdrop » dans le menu passe de l'une à l'autre. Toute photo équirectangulaire déposée dans le dossier
des décors (« Open the backdrops folder ») s'ajoute à la liste.

### Enregistrer ce que montre le casque

Ctrl+Alt+Cmd+V démarre un film, V de nouveau l'arrête (ou « Record what the headset shows » dans le menu).
Le film est une vue à plat de ce que l'on regarde, sans la déformation des lentilles : 1920×1080,
30 images par seconde, H.264, horizon de niveau et mouvements de tête adoucis, avec le son que joue le
Mac (pas le micro). Un point rouge en haut à droite rappelle l'enregistrement ; il n'est pas dans le
film. Les fichiers vont dans `~/Movies/WMR Desk`. Quitter ou mettre en veille termine le film proprement.

### Les raccourcis directs

Tous se font avec Ctrl+Alt+Cmd. Cmd est la touche Windows (ou GUI, Super) d'un clavier PC ; Alt est la
touche que macOS appelle Option.

| Touche | Action |
|---|---|
| R | Recentrer les écrans devant soi |
| M | Amener le pointeur là où l'on regarde |
| ← / → | Fenêtre active sur la moitié gauche / droite ; une seconde fois : écran voisin |
| ↑ / ↓ | Fenêtre active en plein écran / centrée |
| G | Amener la fenêtre active sur l'écran que l'on regarde |
| F | Accrocher la fenêtre active là où l'on regarde, hors des écrans |
| S | Envoyer la fenêtre active sur l'écran suivant |
| T | Disposition automatique de l'écran : libre, maître + pile, grille, une à la fois |
| 1 / 2 / 3 | Nombre d'écrans virtuels (centre, puis droite, puis gauche) |
| Z / X | Texte plus gros / plus petit (taille du bureau) |
| Maj+↑ / Maj+↓ | Écrans plus grands / plus petits |
| Maj+← / Maj+→ | Écrans plus près / plus loin |
| B / N | Image plus lumineuse / plus sombre |
| C | Courbe / plat |
| P | Caméras : sous les écrans (clavier), partout, coupées |
| V | Démarrer / arrêter l'enregistrement vidéo |
| H | Afficher les raccourcis |
| Q | Quitter |

Les mêmes actions sont dans le menu `VR` de la barre de menus et en ligne de commande :
`./build/wmr_desk ctl recenter`, ou `ctl menu` pour le menu. Liste complète : `./build/wmr_desk --help`.

### Stream Deck

`make buttons` écrit dans `~/Applications/WMRDesk Buttons` une petite app par commande (menu, recentrer,
accrocher, écran suivant, décor, disposition, veille, réveil) et l'image de sa touche. Dans l'app Stream
Deck : action « Système > Ouvrir » sur une touche, choisir l'app, puis son image.

## Démarrage automatique

```bash
make install-agent      # make uninstall-agent pour revenir en arrière
make check-agent        # les deux autorisations sont-elles accordées ?
```

L'app est copiée dans `~/Applications/WMRDesk.app` et lancée à l'ouverture de session dès que le casque est
branché (journal : `~/Library/Logs/wmr_desk.log`). Elle a sa propre identité : lui accorder
**Enregistrement de l'écran** et **Accessibilité** dans Réglages Système > Confidentialité et sécurité
(macOS le propose à l'installation). `make restart-agent` passe la main à l'agent sans fermer la session.
Après Ctrl+Alt+Cmd+Q, l'agent ne relance rien : `open ~/Applications/WMRDesk.app`.

Signée ad hoc, l'app perd ces autorisations à chaque recompilation. Pour les garder, la signer avec une
identité de développeur : `make install-agent SIGN_ID="Apple Development: …"`. Une ligne
`SIGN_ID := Apple Development: …` dans un fichier `.signing.mk` rend ce choix permanent.

## Limites

- Suivi 3DOF (rotation seule). La correction de dérive suppose une pièce immobile et assez lointaine :
  casque porté, elle a rattrapé une vraie dérive, mais ses erreurs n'ont pas été mesurées. En cas de
  doute, Ctrl+Alt+Cmd+R recentre.
- 34 à 45 ms entre le rendu et la dalle, imposés par macOS et compensés par prédiction : si l'écran traîne
  ou rebondit quand la tête bouge, ajuster avec `./build/wmr_desk ctl predict+` ou `predict-`.
- Si `wmr_desk` est tué pendant que le casque est éteint, le casque reste éteint : le relancer
  (`make start`, ou l'agent s'en charge) le rallume.
- L'écran de verrouillage et la fenêtre de login échappent au rendu VR : session verrouillée, macOS
  n'affiche plus rien de `wmr_desk`. Leur lisibilité dans le casque n'a pas été vérifiée.
- Si le pointeur se comporte mal, `./build/wmr_desk ctl cursor:captured` revient à celui de la capture d'écran.
