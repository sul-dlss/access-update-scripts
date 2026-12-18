#!/bin/bash

# Usage:
#   GITHUB_TOKEN=my-private-token REPOS_PATH=/home/access-update-scripts/infrastructure WORKSPACE=/workspace ./autupdate.sh

SCRIPT_PATH=$(cd "$(dirname "$0")" ; pwd -P)
REPOS_FILE="${REPOS_PATH:-$SCRIPT_PATH}/projects.yml"
REPOS=$(./repos_wanting_update.rb $REPOS_FILE)
CLONE_LOCATION=${WORKSPACE:-$TMPDIR}

# `bundle update --bundler` with no version selects the highest bundler on rubygems,
# including prereleases, and writes it to BUNDLED WITH in every project's Gemfile.lock.
# Look up the latest stable release once and pin to it instead. This asks rubygems
# directly rather than shelling out to `gem`, which resolves to the system Ruby here
# while GEM_HOME still points at the RVM gemset.
STABLE_BUNDLER=$(curl -sS https://rubygems.org/api/v1/versions/bundler/latest.json |
  sed -n 's/.*"version":"\([^"]*\)".*/\1/p')

if [ -z "$STABLE_BUNDLER" ]; then
  echo "ERROR LOOKING UP LATEST STABLE BUNDLER VERSION"
  exit 1
fi

cd $CLONE_LOCATION
mkdir -p $CLONE_LOCATION/.autoupdate
cd $CLONE_LOCATION/.autoupdate

mkdir gem_report
mkdir npm_report
mkdir yarn_report

GEM_SUCCESS_REPORTS_ARRAY=("/dev/null")
NPM_SUCCESS_REPORTS_ARRAY=("/dev/null")
YARN_SUCCESS_REPORTS_ARRAY=("/dev/null")

# Ruby / Rails applications
for item in $REPOS; do
  IFS='/' read org repo <<< "$item"
  retVal=-1

  echo "$org/$repo"
  cd $CLONE_LOCATION/.autoupdate
  git clone git@github.com:$org/$repo
  cd $repo
  git fetch origin
  git checkout -B update-dependencies
  # This allows our default branches to vary across projects
  git reset --hard $(git symbolic-ref refs/remotes/origin/HEAD)

  if [[ -f '.autoupdate/preupdate' ]]; then
    .autoupdate/preupdate

    # If a project's preupdate script succeeds and said project does not have any updates in the `update` block below,
    # such as the speech-to-text project which is pure Python and doesn't use CircleCI, then we need to set retVal here
    # or else the git commit and push below are short-circuited.
    retVal=$?

    if [ $retVal -ne 0 ]; then
      continue
    fi
  fi

  if [[ -f '.autoupdate/update' ]]; then
    .autoupdate/update
  else
    if test -f '.circleci/config.yml' && grep -q ruby-rails .circleci/config.yml; then
      latest=$(circleci orb get sul-dlss/ruby-rails --json --jq '.latest_version')

      if [ -z "$latest" ]; then
        echo "ERROR LOOKING UP LATEST CIRCLECI ORB VERSION ${repo}"
      else
        sed -i -e "s/sul-dlss\/ruby-rails@.*/sul-dlss\/ruby-rails@$latest/" .circleci/config.yml

        retVal=$?

        git add .circleci/config.yml &&
          git commit -m "Update CircleCI orb"

        if [ $retVal -ne 0 ]; then
          echo "ERROR UPDATING CIRCLECI ORB ${repo}"
        fi
      fi
    fi

    if [[ -f 'Gemfile.lock' ]]; then
      bundle update --bundler="$STABLE_BUNDLER" > $CLONE_LOCATION/.autoupdate/gem_report/$repo.txt
      bundle update >> $CLONE_LOCATION/.autoupdate/gem_report/$repo.txt

      retVal=$?

      git add Gemfile.lock >> $CLONE_LOCATION/.autoupdate/gem_report/$repo.txt &&
        git commit -m "Update Ruby dependencies" >> $CLONE_LOCATION/.autoupdate/gem_report/$repo.txt

      if [ $retVal -ne 0 ]; then
        echo "ERROR UPDATING RUBY ${repo}"
        cat $CLONE_LOCATION/.autoupdate/gem_report/$repo.txt
      fi
    fi

    if [[ -f 'yarn.lock' ]]; then
      yarn upgrade > $CLONE_LOCATION/.autoupdate/yarn_report/$repo.txt

      retVal=$?

      git add yarn.lock &&
        git commit -m "Update Yarn dependencies"

      if [ $retVal -ne 0 ]; then
        echo "ERROR UPDATING YARN ${repo}"
        cat $CLONE_LOCATION/.autoupdate/yarn_report/$repo.txt
      fi
    fi

    if [[ -f 'package-lock.json' ]]; then
      npm update > $CLONE_LOCATION/.autoupdate/npm_report/$repo.txt &&
        npm audit fix > $CLONE_LOCATION/.autoupdate/npm_report/$repo.txt

      retVal=$?

      git add package-lock.json package.json &&
        git commit -m "Update NPM dependencies"

      if [ $retVal -ne 0 ]; then
        echo "ERROR UPDATING NPM ${repo}"
        cat $CLONE_LOCATION/.autoupdate/npm_report/$repo.txt
      fi
    fi

    # Keep @herb-tools/linter on the herb gem's version. Herb releases the two together, and repos pin the
    # linter exactly, so the updates above move the gem but not the linter. `herb-lint --upgrade` then bumps
    # .herb.yml and turns off any newly introduced rule the code would fail; the commit message lists them.
    herb_gem=$(sed -n 's/^    herb (\([0-9][0-9.]*\).*)$/\1/p' Gemfile.lock 2>/dev/null | head -1)
    herb_linter=$(node -p 'require("./package.json").devDependencies?.["@herb-tools/linter"] ?? ""' 2>/dev/null)

    if [[ -n "$herb_gem" && -n "$herb_linter" && "$herb_gem" != "$herb_linter" ]]; then
      herb_report=$CLONE_LOCATION/.autoupdate/yarn_report/$repo-herb.txt
      herb_upgrade_report=$CLONE_LOCATION/.autoupdate/yarn_report/$repo-herb-upgrade.txt
      : > $herb_upgrade_report

      if [[ -f 'yarn.lock' ]]; then
        yarn add --dev --exact "@herb-tools/linter@$herb_gem" > $herb_report 2>&1
      else
        npm install --save-dev --save-exact "@herb-tools/linter@$herb_gem" > $herb_report 2>&1
      fi

      retVal=$?

      if [ $retVal -eq 0 ] && [[ -f '.herb.yml' ]]; then
        ./node_modules/.bin/herb-lint --upgrade --no-color > $herb_upgrade_report 2>&1
        retVal=$?
      fi

      if [ $retVal -eq 0 ]; then
        for file in package.json yarn.lock package-lock.json .herb.yml; do
          [[ -f $file ]] && git add $file
        done
        git commit -m "Update Herb linter to $herb_gem" -m "$(cat $herb_upgrade_report)"
      else
        echo "ERROR UPDATING HERB LINTER ${repo}"
        cat $herb_report $herb_upgrade_report
      fi
    fi
  fi

  if [[ -f '.autoupdate/postupdate' ]]; then
    .autoupdate/postupdate
    if [ $? -ne 0 ]; then
      continue
    fi
  fi

  if [ $retVal -eq 0 ]; then
    git push origin update-dependencies &&
      hub pull-request -f -m "Update dependencies"

    retVal=$?
    if [ $retVal -eq 0 ]; then
      if [[ -f 'Gemfile.lock' ]]; then
        GEM_SUCCESS_REPORTS_ARRAY+=("$CLONE_LOCATION/.autoupdate/gem_report/$repo.txt")
      fi

      if [[ -f 'yarn.lock' ]]; then
        YARN_SUCCESS_REPORTS_ARRAY+=("$CLONE_LOCATION/.autoupdate/yarn_report/$repo.txt")
      fi

      if [[ -f 'package-lock.json' ]]; then
        NPM_SUCCESS_REPORTS_ARRAY+=("$CLONE_LOCATION/.autoupdate/npm_report/$repo.txt")
      fi
    else
      echo "ERROR PUSHING ${repo}"
    fi
  fi

  echo " ===== "
done

cd $SCRIPT_PATH
./slack_bot.rb "Dependency Updates Shipped!"
./slack_bot.rb "`cat ${GEM_SUCCESS_REPORTS_ARRAY[*]} | grep "(was " | cut -f 2-5 -d " " | sort | uniq`"
