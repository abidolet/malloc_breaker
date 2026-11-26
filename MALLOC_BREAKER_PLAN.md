# Plan d'implémentation — projet `malloc-breaker`

Ce document est la spécification de référence du malloc-breaker commun à `abidolet/libft` et `abidolet/nm`. Les décisions marquées **[DÉCIDÉ]** ont été validées par le propriétaire. Il est rédigé dans le dépôt libft en attendant la création du dépôt `abidolet/malloc-breaker`, où il devra être déplacé.

L'agent ne pousse jamais et ne crée pas le dépôt : le propriétaire exécute.

---

## 0. But et contexte

Vérifier qu'un programme survit à l'échec de **chacun** de ses `malloc`, l'un après l'autre : pas de crash, pas de fuite, pas d'accès mémoire invalide.

L'outil existant dans nm (`tester/malloc_breaker/malloc_breaker.c`, 33 lignes) se branche par `-Wl,--wrap=malloc` et impose de recompiler la cible avec `make BREAKER=1`. Le nouvel outil doit se brancher **sans recompiler la cible**, pour servir à n'importe quel projet.

---

## 1. Décisions

- **Dépôt séparé** `abidolet/malloc-breaker` **[DÉCIDÉ]**, à créer public pour être cloné sans jeton par les CI des projets consommateurs.
- **Dépôt minimal [DÉCIDÉ]** : une branche `main` et une CI de PR. Pas de `dev`, pas de `docs`, pas de bot.
- **Mécanisme : bibliothèque `LD_PRELOAD` [DÉCIDÉ]**, validé par prototype (section 4).
- **Première version : tous les `malloc` du processus cible échouent tour à tour**, y compris ceux de la libc **[DÉCIDÉ]**.
- **Les consommateurs suivent `main`, sans SHA épinglé [DÉCIDÉ]** : l'outil n'est plus censé bouger une fois terminé.
- Un seul breaker pour libft et nm **[DÉCIDÉ]**.

---

## 2. Composants

```
Makefile                  construit libmalloc_breaker.so
src/malloc_breaker.c      la bibliothèque LD_PRELOAD
malloc-breaker            le lanceur (bash)
tests/                    cibles témoin et script de test
```

### 2.1 La bibliothèque

- Définit `malloc` ; appelle le vrai `malloc` trouvé par `dlsym(RTLD_NEXT, "malloc")`.
- **N'est active que dans le processus cible** : variable `MALLOC_BREAKER_TARGET` comparée au nom court du programme (`program_invocation_short_name`). Dans tout autre processus (valgrind lui-même, un shell intermédiaire), elle laisse passer sans compter.
- `MALLOC_FAIL_AT=<n>` : le n-ième `malloc` du processus cible renvoie `NULL` avec `errno = ENOMEM`.
- `MALLOC_COUNT_FILE=<chemin>` : à la sortie du processus, écrit le nombre de `malloc` comptés.
- Seul `malloc` est intercepté. `calloc` et `realloc` ne le sont pas dans la première version.

### 2.2 Le lanceur

```
malloc-breaker [options] -- <commande> [arguments]
```

1. **Comptage** : lance la commande une fois, lit le nombre de `malloc` (N).
2. **Boucle** : pour i de 1 à N, relance la commande sous valgrind avec `MALLOC_FAIL_AT=i`.
3. **Verdict par itération** : KO si le processus est tué par un signal, ou si valgrind signale une fuite ou un accès invalide. Le code de retour propre au programme est ignoré (un programme qui échoue proprement est un succès).
4. Code de sortie ≠ 0 si au moins une itération est KO.

Options : `-j N` (itérations en parallèle, défaut `nproc`), `--junit <fichier>` (un `<testcase>` par itération, avec l'extrait valgrind et la commande de reproduction), `--log-dir <dossier>`, `--valgrind-opts "<...>"`, `--timeout <secondes>` (délai maximal par exécution, comptage compris ; une itération qui le dépasse est tuée et jugée KO de type `timeout` ; sans l'option, pas de délai).

Options valgrind validées :

```
--soname-synonyms=somalloc=nouserintercepts
--leak-check=full --show-leak-kinds=all --errors-for-leak-kinds=all
--error-exitcode=<code réservé>
--vgdb=no
```

`--vgdb=no` évite les tubes `vgdb` que valgrind laisse dans `TMPDIR` quand il est tué (délai dépassé, interruption).

---

## 3. Utilisation par un projet consommateur

- Cloner `main` du dépôt, lancer `make`, appeler `malloc-breaker -- <commande>`.
- Variable `MALLOC_BREAKER_DIR` : si elle pointe vers une copie existante, pas de clone. Sinon le projet clone dans un dossier de cache ignoré par git.
- libft l'appelle depuis `tester/run.sh`, une fois par cas de test (`<binaire> --run <cas>`).

---

## 4. Faits vérifiés par prototype (Fedora 43, valgrind, glibc)

- Sans précaution, `LD_PRELOAD` s'applique aussi au lanceur valgrind, dont les propres `malloc` échouent (segfault ou sortie en erreur). D'où l'activation limitée au processus cible.
- Sans `--soname-synonyms=somalloc=nouserintercepts`, valgrind remplace le `malloc` de la bibliothèque et le compteur reste à 0.
- Avec ces deux précautions : même comptage avec et sans valgrind ; un chemin propre garde son code de retour ; une fuite est détectée (code d'erreur valgrind) ; un déréférencement de `NULL` est détecté (accès invalide, signal).
- Les `malloc` internes de la libc sont comptés (par exemple le tampon de `puts`). La glibc tolère leur échec ; cela ajoute seulement quelques itérations.

---

## 5. CI du dépôt

Sur les PR vers `main`, dans `container: fedora:43` :

- build de la bibliothèque ;
- tests propres : trois cibles témoin (chemin propre, fuite, crash) et vérification que le lanceur rend le bon verdict pour chacune ;
- `shellcheck` sur le lanceur, `actionlint` ;
- conventions identiques à libft : Conventional Commits, commits de PR sur une ligne, fusion par squash (titre de la PR + liste des commits).

---

## 6. Limites connues (première version)

- Cibles liées dynamiquement uniquement : `LD_PRELOAD` n'a pas d'effet sur un binaire statique.
- `calloc` et `realloc` non interceptés. libft n'utilise que `malloc` et `free` ; à vérifier pour `ft_nm` avant que nm adopte l'outil.
- Si le nombre de `malloc` varie d'une exécution à l'autre, les itérations ne sont pas reproductibles.
- Pas de filtre sur l'appelant : les allocations du code de test lui-même échouent aussi. Les tests doivent donc sortir proprement quand une allocation échoue.
- Seuls les `malloc` du processus d'origine sont dénombrés : ceux qu'un enfant issu de `fork` fait au-delà de ce nombre ne sont pas testés, et un enfant lancé par `exec` portant le même nom réécrit le fichier de comptage.
- La commande doit être le programme lui-même, pas un script enveloppe : valgrind ne trace que le processus qu'il lance. Avec un script, le comptage échoue (code 2).
- Un programme qui se termine par `_exit` ou par un `exec` n'écrit pas son compte : le comptage échoue (code 2).
- Un enfant issu de `fork` qui survit à son parent est jugé trop tôt : l'itération est close à la sortie du parent.
- Un dossier `--log-dir` par exécution : les noms de fichiers sont fixes, et les logs d'une exécution précédente y sont supprimés au démarrage.

---

## 7. Ordre de mise en œuvre

1. Création du dépôt par le propriétaire.
2. Bibliothèque, lanceur, tests témoin ; vérification locale.
3. CI de PR.
4. Branchement dans libft (`tester/run.sh`), puis dans nm quand sa CI sera mise en place.
