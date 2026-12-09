#!/bin/bash

# Create the ai_pr_reviews Jenkins job: ONE job for a whole GitHub organization.
# One-time setup. Afterwards, change the ORG parameter in the Jenkins GUI to go live.
# See docs/ai-pr-reviews/ADMIN.md
#
# Distributed under the Boost Software License, Version 1.0.
# (See accompanying file LICENSE_1_0.txt or copy at http://boost.org/LICENSE_1_0.txt)

set -xe

ORG=${ORG:-cppalliance}                                  # GitHub organization to serve
JOB_NAME=${JOB_NAME:-ai_pr_reviews}
JENKINS_CI_REPO=${JENKINS_CI_REPO:-cppalliance/jenkins-ci}  # where the Jenkinsfile and scripts are read from
JENKINS_CI_BRANCH=${JENKINS_CI_BRANCH:-master}

scriptlocation="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"

# shellcheck source=/dev/null
. ~/.config/jenkins_credentials

sed -e "s|template_organization|${ORG}|" \
    -e "s|github.com/cppalliance/jenkins-ci</url>|github.com/${JENKINS_CI_REPO}</url>|" \
    -e "s|<name>\*/master</name>|<name>*/${JENKINS_CI_BRANCH}</name>|" \
    "${scriptlocation}/job-templates/ai_pr_reviews_1/config.xml" |
java -jar /usr/bin/jenkins-cli.jar -http -s http://localhost:8080 -auth "$JENKINS_USER:$JENKINS_PASSWORD" create-job "${JOB_NAME}"

set +x
echo ""
echo "Created job ${JOB_NAME} for organization ${ORG}."
echo "Remaining one-time steps (docs/ai-pr-reviews/ADMIN.md):"
echo "  - Jenkins credentials: ai-pr-reviews-webhook-token, ai-pr-reviews-pod-url, ai-pr-reviews-pod-key"
echo "  - GitHub ${ORG} organization webhook:"
echo "      https://jenkins2.cppalliance.org:8443/generic-webhook-trigger/invoke?token=<the webhook token>"
echo "      content type application/json, event: Pull requests"
