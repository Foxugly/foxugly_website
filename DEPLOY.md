# Déploiement — foxugly

foxugly tourne sur l'**EC2 partagée de la flotte** (t3.large, eu-west-1, voir `OPERATIONS.md`) et suit le
**même pattern S3-bundle** : build en CI → bundle dans S3 → SSM dit à l'instance de
télécharger et déployer. **Aucune compilation sur le serveur.**

```
Internet ─► nginx (443/80, partagé)
              ├─ foxugly.com → frontend Angular (/srv/foxugly/www/site)
              │                + /api /django-admin /static → Gunicorn 127.0.0.1:8004
              │                + /media → /srv/foxugly/media
              └─ quizonline.…  (Gunicorn :8000)
            Gunicorn foxugly  [systemd: foxugly-gunicorn.service, :8004]
            secrets : /run/foxugly/.env  [systemd: foxugly-env-fetch.service ← SSM Parameter Store]
            cache    : Redis db 11 (throttling partagé entre workers ; repli LocMem sans `REDIS_URL`)

CI (push main) → build front+back → s3://foxugly-deploy/builds/foxugly/ → SSM (root) :
  miroir nu root  → /var/lib/fleet-deploy/foxugly_website.git fetché au SHA poussé
                    (root n'installe JAMAIS un fichier lu dans l'arbre écrit par l'application)
  privileged step → /usr/local/sbin/foxugly-deploy-privileged.sh (nginx + units)
  app step        → ssm-deploy.sh en `sudo -u foxugly` (venv reconstruit sur place si pas en
                    /usr/bin/python3.14 — l'ancien gardé en .venv.prev, restauré si échec ;
                    pip + migrate + collectstatic)
```

---

## 1. Provisioning (une seule fois)

Sur l'instance (déjà gérée par SSM via le rôle `foxugly-fleet-ec2`). Pré-requis :
`python3.14` (deadsnakes, `/usr/bin/python3.14`) + `python3.14-venv`, `nginx`, **AWS CLI** (pour `s3 cp`). Pas besoin de node/git.

```bash
# Utilisateur foxugly (sans sudo) et dossiers : relire le script, puis le lancer.
curl -fsSL https://raw.githubusercontent.com/Foxugly/foxugly_website/main/deploy/box-setup.sh -o /root/foxugly-box-setup.sh
sudo bash /root/foxugly-box-setup.sh
```

Comme tout le code arrive **par le bundle**, l'ordre de bootstrap est :

1. Créer les **paramètres SSM** `/foxugly/prod/*` (§2) et le **bucket + rôles IAM**
   (`deploy/iam/README.md`), renseigner les **secrets GitHub**.
2. **Pousser sur `main`** : la CI construit le bundle et le déploiement installe tout (units, vhost,
   venv, migrations). Puis, une seule fois, `seed_content` (⚠ écrase le contenu) et `createsuperuser`
   en tant que `foxugly`, avec l'environnement de `/run/foxugly/.env`.

> Ensuite, **chaque push sur `main` déploie tout seul** (build CI → S3 → SSM). Le
> SSM fait extraire le bundle par `foxugly`, installe la **step privilégiée** dans
> `/usr/local/sbin` et l'exécute (sync nginx sites-available
> + symlink + `nginx -t` + reload, sync units + daemon-reload) ;
> puis `ssm-deploy.sh` en `sudo -u foxugly` (venv reconstruit sur place s'il n'est pas en
> Python 3.14 → pip install → migrate → collectstatic) ;
> puis `restart` + normalisation des perms en root (§3.10/§3.11 OPERATIONS.md — modèle
> quizonline). Les évolutions de `deploy/nginx.conf` se déploient donc seules.
> `seed_content` n'est **jamais** rejoué.

---

## 2. Secrets — SSM Parameter Store → `/run/foxugly/.env`

`/run/foxugly/.env` (tmpfs) est régénéré à chaque boot par `foxugly-env-fetch.service`,
qui lit `/foxugly/prod/*`. Créer les paramètres une fois :

```bash
KEY=$(python -c "from django.core.management.utils import get_random_secret_key as g; print(g())")
R="--region eu-west-1"
aws ssm put-parameter $R --type SecureString --name /foxugly/prod/SECRET_KEY --value "$KEY"
aws ssm put-parameter $R --type String --name /foxugly/prod/DEBUG --value False
aws ssm put-parameter $R --type String --name /foxugly/prod/ALLOWED_HOSTS --value foxugly.com,www.foxugly.com
aws ssm put-parameter $R --type String --name /foxugly/prod/CSRF_TRUSTED_ORIGINS --value https://foxugly.com,https://www.foxugly.com
aws ssm put-parameter $R --type String --name /foxugly/prod/SECURE --value True
# GUNICORN_BIND : override explicite. gunicorn.conf.py a désormais 8004 en défaut codé
# en dur → ce paramètre n'est plus indispensable (conservé pour rester explicite).
aws ssm put-parameter $R --type String --name /foxugly/prod/GUNICORN_BIND --value 127.0.0.1:8004
aws ssm put-parameter $R --type String --name /foxugly/prod/GUNICORN_WORKERS --value 2

# Formulaire de contact via Microsoft Graph (sinon les messages sont seulement stockés)
aws ssm put-parameter $R --type String       --name /foxugly/prod/GRAPH_TENANT_ID    --value <tenant>
aws ssm put-parameter $R --type String       --name /foxugly/prod/GRAPH_CLIENT_ID    --value <client-id>
aws ssm put-parameter $R --type SecureString --name /foxugly/prod/GRAPH_CLIENT_SECRET --value <secret>
aws ssm put-parameter $R --type String       --name /foxugly/prod/GRAPH_SENDER       --value contact@foxugly.com
aws ssm put-parameter $R --type String       --name /foxugly/prod/CONTACT_RECIPIENT  --value contact@foxugly.com

# Magic link (lien de connexion par email) — base d'URL des liens
aws ssm put-parameter $R --type String       --name /foxugly/prod/SITE_URL           --value https://www.foxugly.com

# Sentry (optionnel) :  /foxugly/prod/SENTRY_DSN
# PostgreSQL (optionnel) : /foxugly/prod/DB_ENGINE=postgresql + DB_*  (voir .env.example)
```

Voir `backend/.env.example` pour la liste. Après modif (rotation de secrets), en tant
que root (l'utilisateur `foxugly` n'a aucun droit sudo) :
`sudo /bin/systemctl restart foxugly-env-fetch foxugly-gunicorn`.

---

## 3. CI/CD — secrets GitHub Actions

| Secret | Exemple | Rôle |
|---|---|---|
| `AWS_DEPLOY_ROLE_ARN` | `arn:aws:iam::362629935151:role/foxugly-deploy` | rôle assumé par OIDC |
| `EC2_INSTANCE_ID` | `i-0123456789abcdef0` | instance cible (celle de quizonline) |
| `AWS_REGION` | `eu-west-1` | **optionnel** (défaut `eu-west-1`) |

Création des rôles + bucket : **`deploy/iam/README.md`** (étend `foxugly-fleet-ec2`,
crée `foxugly-deploy` OIDC, bucket `foxugly-deploy`).

---

## 4. Déploiement manuel (sans CI)

Le bundle existe déjà en S3 (produit par la CI). Depuis un poste autorisé :
```bash
aws ssm send-command --region eu-west-1 --instance-ids i-0123… \
  --document-name AWS-RunShellScript --parameters '{"commands":[
    "B=$(aws s3 ls s3://foxugly-deploy/builds/foxugly/ --region eu-west-1 | sort | tail -1 | awk \"{print \\$4}\")",
    "aws s3 cp s3://foxugly-deploy/builds/foxugly/$B /tmp/$B --region eu-west-1",
    "sudo -u foxugly sh -c 'umask 027; tar --no-same-owner -xzf - -C /srv/foxugly/foxugly_website' < /tmp/$B",
    "S=<SHA complet (40 car.) du commit du bundle>; M=/var/lib/fleet-deploy/foxugly_website.git",
    "install -d -m 700 /var/lib/fleet-deploy; [ -d $M ] || git init --quiet --bare $M",
    "git --git-dir=$M fetch --quiet --depth=1 https://github.com/Foxugly/foxugly_website.git $S && git --git-dir=$M cat-file -e $S^{commit}",
    "git --git-dir=$M show $S:deploy/foxugly-deploy-privileged.sh > /usr/local/sbin/foxugly-deploy-privileged.sh && chown root:root /usr/local/sbin/foxugly-deploy-privileged.sh && chmod 0755 /usr/local/sbin/foxugly-deploy-privileged.sh",
    "/usr/local/sbin/foxugly-deploy-privileged.sh $M $S",
    "sudo -u foxugly bash /srv/foxugly/foxugly_website/deploy/ssm-deploy.sh",
    "systemctl restart foxugly-gunicorn",
    "chown -R -h foxugly:foxugly /srv/foxugly/foxugly_website && sudo -u foxugly chmod -R g-w,o-rwx /srv/foxugly/foxugly_website"]}'
```

---

## 5. Exploitation

```bash
sudo systemctl status foxugly-gunicorn    # Gunicorn foxugly (:8004)
sudo journalctl -u foxugly-gunicorn -f    # logs applicatifs
sudo systemctl restart foxugly-gunicorn
```

### Permissions (schéma durable)

Utilisateur Unix dédié **`foxugly`**, sans aucun droit sudo (`OPERATIONS.md §3.31`) :

| Dossier | Propriétaire | Lu par nginx |
|---|---|---|
| `/srv/foxugly/foxugly_website` (code, venv) | `foxugly:foxugly` 750 | non |
| `/srv/foxugly/www/site` (build Angular) | `foxugly:www-data` 2750 | oui |
| `/srv/foxugly/media` (logos envoyés) | `foxugly:www-data` 2750 | oui |

Le déploiement renormalise le code (750/640) ; les units portent `UMask=0027`.

---

## 6. Monitoring / santé

Sonde dédiée : **`GET https://www.foxugly.com/health`** → `200 {"status":"ok"}`.
Elle traverse toute la chaîne (nginx → Gunicorn → Django → DB : un `SELECT 1`) et
renvoie **503** si la base est injoignable. `access_log` coupé côté nginx (pings
fréquents). Accepte `/health` et `/health/`.

- **UptimeRobot** (ou autre) : surveiller l'URL `/health`, type *keyword* `ok` ou
  simplement *HTTP 200*. La CI fait déjà ce check après chaque déploiement.
- Vérif manuelle : `curl -fsS https://www.foxugly.com/health`.
- Sonde plus stricte possible (vérifier `status==ok` dans le JSON) côté monitoring.

L'endpoint nginx (`location ~ ^/health/?$`) est livré dans `deploy/nginx.conf` et
appliqué automatiquement par `foxugly-deploy-privileged.sh` (sync + `nginx -t` + reload).

---

## 7. Migration SQLite → PostgreSQL

foxugly réutilise le **PostgreSQL local déjà présent** sur l'EC2 (celui de quizonline) :
on y crée une base + un user `foxugly` dédiés. **Aucun changement de code** (`settings.py`
est piloté par env, `psycopg` est dans `requirements.txt`). Données transférées via
`dumpdata`/`loaddata` (agnostique du moteur).

> ⚠️ Fenêtre de bascule : entre le dump (2) et le `loaddata` (4), toute écriture
> (formulaire de contact, édition admin) irait dans SQLite et serait perdue. Stopper
> Gunicorn le temps de la bascule (~1 min de 502) garantit l'absence de perte.

```bash
# 0. (recommandé) geler les écritures
sudo systemctl stop foxugly-gunicorn

# 1. base + user dans le postgres existant (PWD fort)
PWD_FOX='...'
sudo -u postgres psql -v ON_ERROR_STOP=1 <<SQL
CREATE USER foxugly WITH PASSWORD '${PWD_FOX}';
CREATE DATABASE foxugly OWNER foxugly ENCODING 'UTF8' TEMPLATE template0;
SQL

# 2. dump des données SQLite (AVANT toute bascule d'env)
sudo -u foxugly bash -c '
  set -a; . /run/foxugly/.env; set +a
  cd /srv/foxugly/foxugly_website/backend && . .venv/bin/activate
  python manage.py dumpdata --natural-foreign --natural-primary \
    -e contenttypes -e auth.permission -e admin.logentry -e sessions.session \
    --indent 2 -o /tmp/foxugly_data.json'

# 3. params SSM (depuis CloudShell/poste admin — l'instance n'a pas ssm:PutParameter)
R="--region eu-west-1"
aws ssm put-parameter $R --type String       --name /foxugly/prod/DB_ENGINE   --value postgresql
aws ssm put-parameter $R --type String       --name /foxugly/prod/DB_NAME     --value foxugly
aws ssm put-parameter $R --type String       --name /foxugly/prod/DB_USER     --value foxugly
aws ssm put-parameter $R --type SecureString --name /foxugly/prod/DB_PASSWORD --value "$PWD_FOX"
aws ssm put-parameter $R --type String       --name /foxugly/prod/DB_HOST     --value 127.0.0.1
aws ssm put-parameter $R --type String       --name /foxugly/prod/DB_PORT     --value 5432

# 4. régénérer l'env + créer le schéma + charger les données dans postgres
sudo systemctl restart foxugly-env-fetch
grep '^DB' /run/foxugly/.env            # vérifier les 6 vars
sudo -u foxugly bash -c '
  set -a; . /run/foxugly/.env; set +a
  cd /srv/foxugly/foxugly_website/backend && . .venv/bin/activate
  python manage.py migrate --noinput
  python manage.py loaddata /tmp/foxugly_data.json'

# 5. redémarrer + vérifier
sudo systemctl start foxugly-gunicorn
curl -fsS https://www.foxugly.com/health
sudo -u postgres psql -d foxugly -c "SELECT count(*) FROM content_page;"
rm -f /tmp/foxugly_data.json                   # contient des données → ne pas laisser traîner
```

`db.sqlite3` est conservé comme **backup** (à supprimer seulement après quelques jours
de prod Postgres sereins). Backups : couverts par la sauvegarde de flotte
(`fleet-db-backup.timer`, dump hebdo de **toutes** les bases vers `s3://foxugly-db-backups/` + snapshot
DLM du volume, `OPERATIONS.md §3.23`) — rien à configurer par site.

---

## Notes
- **Base** : PostgreSQL local (§7) ; `DB_ENGINE` absent = repli SQLite (`backend/db.sqlite3`, dev).
  **Médias** dans `/srv/foxugly/media/` (hors bundle, persistés entre
  déploiements, couverts par le snapshot DLM hebdo du volume).
- **Frontend** : buildé en CI et livré dans le bundle ; nginx le sert directement.
- Passage à **PostgreSQL** : aucun changement de code (`settings.py` est déjà piloté
  par env). Définir `DB_ENGINE=postgresql` + `DB_*` dans SSM `/foxugly/prod/`
  (`psycopg` est déjà dans `requirements.txt`).
