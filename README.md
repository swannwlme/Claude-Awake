<p align="center">
  <img src="Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" alt="Icône de Claude Awake">
</p>

# Claude Awake

Application macOS de barre des menus (Swift / AppKit) qui empêche la mise en veille du Mac
tant que Claude Code, l'app ChatGPT (qui intègre Codex) ou Codex CLI travaille, puis rétablit
la veille normale dès que la tâche est terminée.

Lancez une longue tâche, fermez le capot si vous le souhaitez : le Mac reste éveillé juste le temps
nécessaire.

> Projet personnel, non officiel : il n'est ni affilié à Anthropic ou OpenAI, ni approuvé par eux.
> « Claude », « ChatGPT » et « Codex » sont des marques de leurs propriétaires respectifs.

## Installation

Prérequis : macOS 13 ou plus récent, [Xcode](https://developer.apple.com/xcode/) et
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/swannwlme/Claude-Awake.git
cd Claude-Awake
./build.sh
ditto "build/Claude Awake.app" "/Applications/Claude Awake.app"
open "/Applications/Claude Awake.app"
```

Au premier lancement :

1. l'app s'ajoute aux applications lancées au démarrage (désactivable dans son menu) ;
2. elle installe ses hooks Claude Code : relancez les sessions déjà ouvertes ;
3. elle propose d'activer le mode capot fermé (mot de passe administrateur, facultatif).

> ⚠️ Capot fermé, un Mac qui travaille chauffe davantage : ne le rangez pas dans un sac.

## Fonctionnement

### Claude Code

- Au lancement, l'app ajoute ses hooks dans `~/.claude/settings.json` (vos réglages et hooks existants
  sont conservés ; une copie est faite dans `settings.json.claude-awake-backup`).
- Les hooks appellent l'exécutable de l'app avec `--claude-awake-hook` :
  - `UserPromptSubmit`, `PreToolUse`, `PostToolUse` → la session est marquée « au travail » ;
  - `Stop`, `SessionEnd` → la session est retirée.
- Une tâche interrompue (Échap / Stop) ne déclenche pas le hook `Stop` : l'app lit aussi l'état
  `busy`/`idle` publié dans `~/.claude/sessions/<pid>.json` ou, à défaut, la fin de la transcription.
- Chaque session active est un fichier dans `~/Library/Application Support/Claude Awake/sessions/`.
  Le Mac reste éveillé tant qu'il en reste au moins une.

### ChatGPT et Codex

- L'app lit (sans rien modifier) les journaux `~/.codex/sessions/**/rollout-*.jsonl` :
  `task_started` → au travail ; `task_complete` ou `turn_aborted` (interruption) → terminé.
- Une tâche laissée ouverte par un crash est écartée si aucun processus `codex` ne tient son journal.
- Limite : les conversations ChatGPT classiques et les tâches cloud s'exécutent sur les serveurs
  d'OpenAI, sans journal local ; elles ne sont pas détectées.

### Veille

- Capot ouvert : assertion IOKit `PreventUserIdleSystemSleep` (l'écran peut s'éteindre).
- Capot fermé : `pmset -a disablesleep 1`, via une règle sudoers limitée à
  `pmset -a disablesleep 0|1`, installée une seule fois avec votre mot de passe administrateur
  (`/etc/sudoers.d/claude-awake`).

## Sécurités

- **Batterie** : veille rétablie sous 20 % sur batterie (reprise à 25 % ou sur secteur).
- **Température** : veille rétablie si l'état thermique devient « serious » ou « critical ».
- **Crash de Claude** : chaque session mémorise le PID du processus `claude` ; une session dont le
  processus a disparu est purgée. Une session sans signe de vie depuis 2 h est aussi purgée.
- **Crash de l'app** : l'assertion IOKit est libérée par le noyau ; un processus chien de garde
  détaché rétablit `disablesleep 0` si l'app meurt ; un marqueur persistant le rétablit aussi au
  prochain lancement ; SIGTERM/SIGINT/SIGHUP et les exceptions non interceptées sont gérés.
- Quand la veille est rétablie alors que le capot est fermé (sans écran externe), le Mac est mis en
  veille immédiatement.

## Diagnostic

`"Claude Awake.app/Contents/MacOS/Claude Awake" --claude-awake-status` affiche les tâches détectées.

## Désinstallation

1. Menu **Avancé → Retirer les hooks Claude Code** et **Retirer l'autorisation capot fermé…**
2. Décocher **Lancer au démarrage**, quitter l'app et la supprimer.

## Licence

[MIT](LICENSE)
