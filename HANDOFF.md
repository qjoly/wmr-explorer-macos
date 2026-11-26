# HANDOFF — Lenovo Explorer (WMR) sur Mac mini M4, macOS 27

> **Objectif final** : piloter entièrement le Mac à travers le casque, seul écran ou à côté d'un moniteur.
> **État** : `wmr_desk` affiche le bureau macOS sur un à trois écrans virtuels dans le casque, suivi de tête
> 3DOF dont la dérive est corrigée par les caméras, 90 fps, menu Ctrl+Alt (fenêtres et actions), fenêtres
> pavées au clavier ou accrochées librement dans l'espace, pointeur dessiné au rendu qui suit le regard,
> décor 360°, démarrage automatique installé.
> Toute la chaîne est mesurée à l'écran ; il manque le retour d'un essai prolongé casque sur la tête.

## Ce qui tourne

```
runtime/   wmr_device  HID (IMU 1 kHz, capteur de présence) + USB (caméras 90 Hz), reconnexion automatique
           wmr_calib   calibration usine (JSON) -> repères tête/yeux/caméras, modèle de lentille
           wmr_fusion  orientation 3DOF : gyro + gravité, biais gyro appris au repos, prédiction
           wmr_compass boussole visuelle : dérive du cap mesurée sur un panorama par caméra
           wmr_rt      API : état, pose prédite à une date, images caméra
apps/desk/ main        options, écrans virtuels, raccourcis, commandes, agent
           vdisplay    CGVirtualDisplay (privé) : création, tailles, disposition
           capture     un SCStream par écran virtuel
           renderer    Metal, cadencé par CAMetalDisplayLink, chien de garde
           shaders.h   un fragment par pixel de dalle ; geometry.h : la même géométrie côté CPU (regard)
           windows     liste, activation, déplacement et pavage des fenêtres (API Accessibilité)
           palette     le menu Ctrl+Alt : panneau non activant, liste filtrée à la frappe
           recorder    film H.264 de ce que montre le casque (AVAssetWriter)
apps/      rt_console (pose en direct), pose_server (WebSocket), eye_view (simulateur de lentille), tests
legacy/    essais de l'étape précédente (sonde brute, VO monoculaire OpenCV, démos Metal) : non maintenus
```

Chaîne `wmr_desk` : écrans `CGVirtualDisplay` 1440×900@2x 90 Hz (0 centre et principal, 1 droite, 2 gauche ;
deux par défaut)
→ `SCStream` sans pointeur → textures mipmappées → pixel de dalle → rayon (lentille usine, par canal R/G/B)
→ intersection avec les écrans sur un cylindre (ou des plans tangents), caméras reprojetées dessous,
pointeur et HUD par-dessus. Pose prédite à la date de présentation mesurée + `extraPredictMs`.

## Faits établis (ne pas régresser)

- **Repères** : chaque `Rt` du JSON amène les coordonnées HT0 (caméra gauche) vers l'élément. Tête = milieu
  des yeux, axes OpenXR (x droite, y haut, z arrière). L'IMU brute donne `tête = (-y, -x, -z)` à 0,8° près,
  identique au mapping codé en dur par OpenHMD.
- **IMU** : paquet 0x01 = 4 échantillons à 1 ms ; gyro = somme de 8 sous-échantillons × 1,25e-4 rad/s ;
  calibré = `mix · brut + biais` (comme Monado). Biais résiduel de 0,008 à 0,016 rad/s : sans apprentissage
  au repos, le lacet dérive de 0,5 à 0,9°/s. L'apprentissage est gelé quand le casque est porté, et un
  casque porté dès le lancement ne repose jamais : `wmr_desk` garde donc le dernier biais (`gyroBias` dans
  les préférences) et le rend au runtime au démarrage (`wmr_rt_set_gyro_bias`).
- **Lentilles** : `pixel → (p - c)·(1 + k1 r² + k2 r⁴ + k3 r⁶) + c → inv(Affine) → tangentes`, par canal,
  en coordonnées de dalle entière. FOV ≈ 102° × 102° par œil.
- **Caméras** : paramètres `cx, cy, fx, fy, k1..k6, codx, cody, p2, p1, rayon` (modèle Azure Kinect 6KT),
  f ≈ 269 px. Une frame sur trois est longue pose (type 0 dans le pied de trame). Flux bloqué après un
  kill : OFF → `clear_halt` → ON au démarrage.
- **hidapi + libusb** cohabitent ; ne jamais réclamer l'interface HID 2 en libusb.
- **Un seul processus** à la fois sur le casque : la lecture de la calibration échoue tant qu'un autre
  (par exemple `wmr_desk`) tient le flux IMU. `make test-render` et `make check` demandent donc `make stop`.
- **Présence** : rapport d'entrée `{0x01, 0|1}` du HID `17ef:b801`, émis au changement seulement (état
  inconnu au lancement). Sert au recentrage, au réveil de la dalle et à geler le biais. Tant qu'il est
  inconnu, c'est l'immobilité du casque qui autorise la veille de la dalle.
- **Affichage** : la présentation synchronisée arrive 3 rafraîchissements (33,3 ms) après le début du
  rendu, quel que soit `preferredFrameLatency` ; 4 (44,4 ms) observés avec une session de partage d'écran
  active (cause non vérifiée). Le lien annonce toujours 33,3 : la prédiction suit le retard mesuré.
  `presentDrawable:atTime:` est interdit avec `CAMetalDisplayLink`.
- **Display link** : macOS cesse parfois de l'appeler alors que la fenêtre reste visible (image figée, cause
  inconnue). Le chien de garde le recrée après 1,2 s sans image, puis passe à la boucle bloquante au
  troisième échec. Invalider deux fois un `CAMetalDisplayLink` plante dans QuartzCore.
- **Veille de la dalle** : les flux de capture s'arrêtent (« not shareable »), le casque reste en ligne,
  tout reprend 2 s après le réveil. Le chien de garde ignore session verrouillée et dalle endormie.
- **Pointeur** : `CGSCurrentCursorSeed` (privé), `NSCursor.currentSystemCursor` et `CGCursorIsVisible`
  reflètent bien le curseur des autres apps sur macOS 27. Dessiné au rendu, il devance de 25 ms celui de
  la capture (14 px d'écart à 600 pt/s).
- **Timers bridés** : un processus lancé depuis hooked/agent a ses timers étirés (2 ms → 13 ms). Seuls les
  threads temps réel y échappent (`wmr_thread_realtime`).
- **Session verrouillée** : rien n'est présenté, le display link tombe à 1 Hz, l'API Accessibilité renvoie
  des fenêtres vides. Les snapshots hors écran fonctionnent quand même.
- **Fenêtres** : le bureau, la barre de menus et les widgets apparaissent aussi comme fenêtres AX ; seuls
  les sous-rôles standard/dialogue/flottant sont déplacés. `_AXUIElementGetWindow` (privé) relie une
  fenêtre AX à son numéro. Les raccourcis sont résolus par caractère (Ergo-L).
- **Menu Ctrl+Alt** : déclenché en scrutant l'état du clavier à 60 Hz (aucune permission requise) : Ctrl+Alt seuls,
  relâchés en moins de 0,7 s. Les compteurs d'événements arrivent en retard : on regarde aussi les touches
  enfoncées. Un appel de ces compteurs avec `kCGEventSourceStatePrivate` a figé un outil de test : à éviter.
- **Liste des fenêtres** : seules celles à l'écran sont fiables dans `CGWindowList` ; hors écran, les apps
  gardent des fenêtres fantômes. Les apps sans fenêtre visible sont donc listées comme telles et rouvertes
  comme depuis le Dock. `AXRaise` + `activateWithOptions:` suffisent depuis une app accessoire.
- **Écrans qui changent** : pendant une reconfiguration les bornes des écrans sont transitoires ; y déplacer
  des fenêtres les envoie sur la dalle du casque. Rien ne bouge avant 2 s de calme (`layoutSettled`).
  D'un écran retiré, macOS ne laisse parfois que 40 points visibles : le balayage ramène ces fenêtres.
- **Boussole visuelle** (`wmr_compass`) : par caméra, un panorama passe-haut sur une grille azimut ×
  élévation (0,3° par case, de -15° à +65° : en dessous, mains et bureau bougent). Une image rééchantillonnée
  sur cette grille par le modèle de lentille se corrèle avec le panorama : l'erreur de cap est un décalage
  en azimut. Un panorama par caméra, sinon la parallaxe entre elles devient une erreur de cap. Le runtime
  soumet 3 images par seconde, tête lente (< 10°/s), avec l'orientation de la fusion 20 ms avant l'arrivée de
  l'image ; le cap en trop est retiré des poses à 2°/s au plus. Une minute de texture sans accord relance le
  panorama. 1,4 ms par image.
- **Veille du casque** : aucune commande n'éteint la dalle de l'Explorer (Monado n'en connaît pas), elle
  suit le signal HDMI. `CGSConfigureDisplayEnabled` (privé) retire son écran du bureau, caméras arrêtées ;
  l'IMU reste active. Veille et réveil se jugent sur l'inclinaison (le haut vu du casque), qui ne dérive pas
  et ignore un bureau qui vibre : moins de 3° d'écart pendant 2 minutes éteint, 8° rallume. Le détecteur de
  repos de la fusion ne convient pas : la moindre secousse le fait retomber 3 secondes. macOS ne réactive **pas** l'écran si le processus
  meurt (il crée un écran factice 1920×1080) : l'identifiant est noté dans `/tmp/wmr_desk.standby` et le
  lancement suivant le réactive. La fenêtre de rendu doit être masquée avant, sinon elle retombe sur le bureau.
- **Veille, ce qui ne sert à rien** : réinitialiser la carte capteurs (`libusb_reset_device`) coupe bien le
  flux IMU, pour lequel aucune commande d'arrêt n'est connue, mais la température ne bouge pas : 41,5 à
  41,6 °C sur 16 minutes, le palier de la veille simple (44,5 °C allumé). Essai retiré du code. Couper
  l'alimentation demanderait un hub à ports commutables ; celui du casque porte aussi le SSD du projet.
- **Température** : premier mot des paquets IMU, lu avec l'échelle des puces InvenSense (brut / 326,8 + 25),
  supposée : environ 45 °C casque allumé depuis des heures.
- **Fenêtres libres** : elles vivent sur un écran virtuel caché (« WMR Floating », 2560×1600, posé coin à
  coin, une case par fenêtre) et sont capturées une à une (`initWithDesktopIndependentWindow:`), puis
  dessinées en panneaux plats devant les écrans. Le pointeur y est maintenu dans leurs cadres, sauf bouton
  enfoncé. Un flux garde la taille de son ouverture : il est rouvert quand un redimensionnement s'arrête.
- **Menu et fenêtres libres** : le menu vit sur un écran, les fenêtres libres sont dessinées devant. Le
  shader les perce donc là où le menu se trouve (rectangle arrondi, `menu` et `menuScreen`), 50 ms après
  l'ouverture, le temps que le menu atteigne la capture. Menu ouvert, la souris le rejoint dès qu'elle
  bouge : c'est sa seule sortie d'une fenêtre libre. Regard hors des écrans : bord le plus proche, et un
  message au-delà de 17°.
- **Sortir du mode libre** : F en regardant la fenêtre, ou « Put the floating window back on a screen ».
  Lâcher une suiveuse la laisse où elle est, toujours libre.
- **Déplacer une fenêtre libre** : Ctrl+Alt maintenus 0,35 s en la regardant la prennent (cadre clair) ;
  elle garde sa place dans le champ de vision pendant que la tête tourne, calculée dans le fil de rendu
  comme la suiveuse. La souris la décale à la vitesse du pointeur, lequel est ramené à sa place à chaque
  scrutation. Relâcher la pose ; sans rien avoir bougé en moins de 0,7 s, c'est un appui lent : le menu
  s'ouvre. `dropFloat` fixe la nouvelle direction sous le même verrou que la fin du portage, sinon elle
  repart en arrière le temps d'une image. Prise depuis le menu (`move`), elle se pose au prochain appui.
- **Fenêtre suiveuse** : sa direction est tirée par le regard au bord d'une boîte de ±29° × ±17° autour de
  lui, calculée dans le fil de rendu (sinon elle saccade). Elle reste donc en vue et peut être regardée.
- **Moniteur branché** : macOS en fait l'écran principal ; `arrange` le range coin à coin, en bas à gauche.
  En veille, les écrans virtuels sont libérés (`_packed`) et le bureau lui revient ; au réveil ils sont
  recréés. Chaque côté retrouve ses fenêtres (`DeskSaveLayout`, pris avant que les écrans bougent). Lancé
  casque posé, `wmr_desk` démarre en veille. Veille après 30 s quand le capteur dit le casque retiré.
  En quittant, les fenêtres vont au moniteur, pas à la dalle.
- **Écran qui revient** : macOS y remet les fenêtres qu'il portait, écran caché compris. Une fenêtre
  trouvée là sans être suivie est raccrochée si son app a une règle, sinon ramenée sur l'écran central.
- **Changement d'écrans réentrant** : `CGCompleteDisplayConfiguration` délivre la notification de
  changement et fait tourner les timers avant de rendre la main. `_standby` et le fichier de reprise sont
  donc posés avant de retirer l'écran, et `_switching` interdit une seconde bascule imbriquée.
- **Règles par app** : `floatRules` dans les préférences (lacet, tangage, taille, suiveuse, par identifiant
  d'app). Écrites quand on accroche, appliquées toutes les 2 s à la fenêtre la plus récente de l'app, une
  seule tentative par fenêtre ; effacées quand la fenêtre est reposée sur un écran, pas quand elle se ferme.
- **Écrans qui suivent** : hors de vue de tout écran et de toute fenêtre libre pendant 1,5 s, tête calme,
  un recentrage est demandé. Tout recentrage glisse en 0,35 s.
- **Notifications** : pas faites. Une notification de test (`osascript`) n'ouvre aucune fenêtre visible
  dans `CGWindowList` pendant que l'écran est partagé ou capturé : macOS semble les retenir. À reprendre
  avec une vraie bannière sous les yeux.
- **Signature** : signer avec l'identité du trousseau est refusé à l'agent par son garde-fou ; à l'utilisateur
  de lancer `make install-agent SIGN_ID=…` (ou d'écrire `.signing.mk`).
- **Pointeur qui suit le regard** : scruté à 60 Hz ; il faut 6 points de déplacement récent de la souris,
  0,3 s de regard posé sur une autre surface, et aucun bouton enfoncé. Une fois par changement de regard :
  le pointeur qui a rejoint la surface regardée peut la quitter à la main sans y être rappelé. Réglage
  coupé, il agit encore pour une fenêtre libre sans écran derrière elle : rien d'autre n'y mène.
- **Pointeur et fenêtres libres** : le pointeur dessiné passe devant tout ; sur l'écran derrière une
  fenêtre libre, il semblait posé sur elle et le clic partait dessous. `trackPointer` le fait donc changer
  de surface selon ce qui se voit sous lui (rayon depuis la tête) : vers la fenêtre libre quand il entre
  dans sa silhouette, vers l'écran derrière quand il sort de son cadre. Seulement quand la souris bouge,
  jamais bouton enfoncé.
- **Enregistrement** : un passage de rendu de plus, une image sur trois, dans un tampon de commandes à
  part pour ne pas retarder la dalle. Même shader : l'œil devient un sténopé de 90° (pas de distorsion,
  une seule passe pour les trois couleurs), horizon de niveau, lacet et tangage adoucis sur 0,12 s.
  `toHead` garde le vrai repère de tête, pour les messages et les caméras. Rendu directement dans un
  `CVPixelBuffer` (cache de textures Metal), encodé par `AVAssetWriter` en H.264 à 16 Mbit/s. Le message
  de début et le point rouge ne vont pas dans le film. Coût : +0,6 ms de GPU en moyenne, 90 fps tenus.
- **Son du film** : un `SCStream` de plus (`capturesAudio`), image réduite à 2×2 à 1 Hz, sous la même
  autorisation que la capture d'écran. Ses tampons vont tels quels à une piste AAC : images et son sont
  datés sur l'horloge hôte, la séance commençant à la première image. L'écriture ne démarre qu'une fois
  le flux lancé ou refusé, une piste ne s'ajoutant pas après coup. Avec deux pistes l'encodeur n'est pas
  toujours prêt pour une image : elle attend son tour (4 au plus), sinon 3 % des images sautaient.
- **Avant de relancer `wmr_desk`** : regarder `recording` dans `ctl status`. Quitter ferme le film
  proprement, mais le coupe.
- **Décor** : photo équirectangulaire décodée à 8192 px au plus, orientée par le lacet de l'ancre seul
  (l'horizon reste de niveau). Les dérivées se prennent sur l'azimut décalé d'un demi-tour quand il est
  plus régulier, sinon une ligne apparaît dans le dos.
- **Coût GPU** par image : 3 ms avec la salle sombre, 5 ms avec une photo, 6 ms avec une fenêtre libre.
- **Autorisations** : lancé depuis un terminal, `wmr_desk` hérite de celles du terminal ; l'app installée a
  les siennes. Signature ad hoc = autorisations liées au binaire : `make install` les remet à zéro quand il
  change, macOS les redemande.

## Vérifié

- `make test` : calibration et fusion (signes de lacet/tangage, gravité, biais, prédiction).
- `make test-render` : repère de la mire retrouvé à moins de 0,5 px de la projection calculée à part.
- Casque posé : plus de dérive une fois le biais appris (~3 s). Les deux caméras voient la même fenêtre
  aux pixels prédits par la calibration.
- À l'écran : 90,0 fps, 0 frame perdue en régime établi avec 1 à 3 écrans, GPU 3 à 4 ms. Fenêtres déplacées
  puis restaurées, raccourcis reçus, présence et recentrage observés quand le casque a été mis.
- Écrans : ajout et retrait à chaud, changement de taille du bureau, disposition gauche/centre/droite.
- Fenêtres : moitiés, passage à l'écran voisin, plein écran, centre, les trois pavages et leur mise à jour
  quand une fenêtre se ferme, « amener ici » d'après le regard (pose imposée).
- Menu : ouverture par un appui Ctrl+Alt simulé (Ctrl+Alt+touche, Ctrl+Alt+Cmd et appui long ignorés), frappe, flèches, Entrée, Échap,
  survol et clic, bascule entre deux fenêtres, Maj+Entrée vers un second écran, réouverture d'une app minimisée,
  réglages répétés menu ouvert.
- Boussole : `make test` (erreurs de cap synthétiques retrouvées à 0,06° près, balayage ±60° avec 8° de
  dérive, 15° rattrapés après 300 s). Sur le casque posé à l'horizontale : qualité 0,99, et une dérive
  injectée de 0,5°/s (`ctl drift:0.5`) est tenue à 0,2° près ; elle a aussi retiré les 3 à 4° que la fusion
  prend au démarrage avant de connaître son biais.
- Veille : `ctl standby` puis `ctl wake` (écran retiré puis revenu, 90 fps), arrêt des caméras, processus
  tué en veille puis relancé (le casque revient).
- Menu, suite : lancement d'une app non ouverte, fermeture, envoi sur l'écran suivant.
- Pointeur qui suit le regard entre deux écrans et vers une fenêtre libre (mouvements de souris simulés).
- Fenêtre libre : accrochée, déplacée, agrandie, pointeur confiné, reposée sur un écran avec « here ».
- Décor : trois photos, enchaînement, retour à la salle, mémorisation.
- Pointeur dessiné : même position que celui de macOS au pixel près, changement de forme, disparition,
  second écran, bord d'écran.
- Chien de garde : `ctl stall` est détecté en 1,4 s, 90 fps ensuite. Veille puis réveil de la dalle :
  reprise seule.
- Menu devant une fenêtre libre : sur une mire (`ctl mock:float:…` puis `mock:menu:…`, 37 % des pixels de
  la fausse fenêtre rendus à l'écran) et sur le bureau réel, fenêtre suiveuse devant le regard ; souris
  ramenée d'une fenêtre libre au champ de recherche ; message quand le regard est à 120° des écrans.
- Fenêtre libre remise dans l'écran par F et par le menu, raccrochée, suiveuse lâchée sur place.
- Fenêtre libre déplacée : Ctrl+Alt maintenus (touches simulées) et tête tournée de 28°, souris seule,
  commande `move` puis appui ; appui bref, appui lent et appui long sans bouger se comportent comme prévu.
- Moniteur : démarrage en veille casque posé, réveil en 4 à 5 s, aller-retour moniteur ↔ casque avec des
  listes de fenêtres identiques des deux côtés, veille 30 s après avoir retiré le casque, réveil en le
  reprenant.
- Casque porté : le menu au vrai clavier, les fenêtres libres. Lancé casque sur la tête, la boussole a
  retiré 50° en 3 minutes : le biais gyro n'était pas appris (désormais mémorisé). Biais connu, elle
  reste à ±0,5° sur plusieurs minutes.
- Enregistrement, casque porté : 5,2 s, 156 images, 1920×1080 H.264 High à 30 images/s, 15,8 Mbit/s,
  90 fps et aucune image perdue dans le casque pendant ce temps. Avec le son : piste AAC 48 kHz stéréo,
  deux sons système retrouvés (crête à -8 dB), 263 intervalles de 33 ms sur 264. Film fermé proprement
  quand l'app est quittée en cours d'enregistrement. Le décalage entre image et son n'a pas été mesuré.
- Pointeur passant d'une fenêtre libre à un écran et retour : observé casque porté, suivi du regard coupé,
  sans distinguer le passage par le bord du saut par le regard.

## Non vérifié

- Le ressenti casque porté : netteté, échelle, confort, valeur de `extraPredictMs` (12 ms par défaut).
- La veille au bout de 10 minutes quand le capteur croit encore sentir une tête.
- La boussole casque porté : parallaxe quand la tête se déplace, objets proches, scène qui bouge. Le
  journal en garde une trace chaque minute (« compass: … »).
- Le biais gyro mémorisé : son effet sur un lancement casque sur la tête, et sa tenue quand le casque chauffe.
- Un moniteur branché ou débranché pendant l'usage.
- Sens des rotations tête portée (déduit de la calibration, cohérent avec OpenHMD, pas observé).
- Le démarrage à l'ouverture de session lui-même, la veille complète du Mac, le réveil de la dalle quand
  on met le casque.
- Taille du pointeur réglée dans Accessibilité (`CGSGetCursorScale` vaut 1 ici).
- La cause du gel du display link : seul le rattrapage est testé.

## Piste : latence

Avec `displaySyncEnabled = NO`, la capture voit les frames ~5 ms après le début du rendu au lieu de 33,8.
Mais calé sur le vblank, ce chemin devient irrégulier (intervalles de 15 à 18 ms, frames différées) et
peut déchirer l'image. Non retenu. À reprendre en comprenant le chemin direct-to-display.

## Tester

```bash
make all test                      # hors ligne
make stop && make test-render      # rendu contre projection indépendante (casque branché)
./build/rt_console 10              # pose en direct (--config f.json : relit la calibration du casque)
make check                         # mire de test 12 s sur le casque + statistiques
make start                         # bureau VR ; make status ; make stop
./build/wmr_desk ctl pose:0,0,0    # tête imposée (pose:live pour rendre la main), puis ctl recenter
./build/wmr_desk ctl snapshot:/tmp/panel.png
./build/eye_view wmr_config.json /tmp/panel.png /tmp/eyes.png   # vue simulée à travers les lentilles
./build/wmr_desk ctl menu:zen      # ouvre le menu et y tape « zen » ; menu:go valide, "menu:?" le décrit dans le journal
./build/wmr_desk ctl drift:0.5     # fait dériver le cap de 0,5°/s : « compass » dans ctl status doit suivre, head_yaw rester fixe
./build/wmr_desk ctl standby       # éteint le casque (ctl wake le rallume) ; « standby » et « temperature » dans ctl status
./build/wmr_desk ctl float         # accroche la fenêtre active là où pointe la tête ; ctl unfloat la repose
./build/wmr_desk ctl move          # la prend : elle suit pose:… et la souris ; ctl menu la pose
# Sur une mire (--source test) : fausse fenêtre libre, puis faux menu derrière elle, en points de l'écran.
./build/wmr_desk ctl mock:float:/tmp/image.png && ./build/wmr_desk ctl mock:menu:520,300,400,300
./build/wmr_desk ctl record        # démarre un film dans ~/Movies/WMR Desk ; de nouveau pour l'arrêter
./build/wmr_desk ctl scene         # décor suivant
./build/wmr_desk ctl stall         # fait taire le display link : le chien de garde doit le relancer
./build/wmr_desk ctl cursor:both   # pointeur dessiné + pointeur capturé, pour comparer
```

## Suite possible

- [ ] Régler `extraPredictMs` et la taille d'écran par défaut d'après un essai prolongé.
- [ ] Boussole : l'éprouver casque porté ; apprendre le biais gyro à partir de sa pente.
- [ ] 6DOF : porter un vrai VIO (Basalt), pas le VO de `legacy/`.
- [ ] Rendu : n'échantillonner le décor que là où aucun écran ne le couvre (GPU 5 à 6 ms par image).
- [ ] Pointeur piloté par le regard ou par les manettes WMR Bluetooth (045e:065b).
- [ ] Signature stable par défaut, pour ne plus redonner les autorisations à chaque build.
- [ ] Écran de verrouillage et fenêtre de login : voir ce qu'ils donnent dans le casque.
