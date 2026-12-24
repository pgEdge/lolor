#!/bin/bash
set -euo pipefail

RHEL="$(rpm --eval %rhel)"

prepare() {
  if is_suse_platform; then
    setup_zypper_build_env
  else
    setup_dnf_build_env
  fi
  echo "Copying packaging files..."
  cp "${COMPONENT_DIR}/rpm/lolor.spec" ~/rpmbuild/SPECS/

  # The spec's Source0 basename is v<version>.tar.gz (a GitHub tag archive),
  # while %setup expects the lolor-<version>/ directory inside it — which is
  # what release.yml's `git archive --prefix` produces.
  stage_source ~/rpmbuild/SOURCES/v${LOLOR_VERSION}.tar.gz

  # This function is for debugging purpose if you have your own keys. GH workflow sets it
  #import_gpg_keys

  echo "🔧 Installing RPM build dependencies..."
  local defs=(
    --define "lolor_version ${LOLOR_VERSION}"
    --define "lolor_buildnum ${LOLOR_BUILDNUM}"
    --define "pgmajorversion ${PG_MAJOR_VERSION}"
  )
  if is_suse_platform; then
    zypper_builddep ~/rpmbuild/SPECS/lolor.spec "${defs[@]}"
  else
    dnf builddep -y "${defs[@]}" ~/rpmbuild/SPECS/lolor.spec
  fi
}

build() {
  QA_RPATHS=$(( 0xffff )) rpmbuild -ba ~/rpmbuild/SPECS/lolor.spec \
    --define "lolor_version ${LOLOR_VERSION}" \
    --define "lolor_buildnum ${LOLOR_BUILDNUM}" \
    --define "pgmajorversion ${PG_MAJOR_VERSION}"
}

post_build() {
  echo "📤 Copying built RPMs to /output..."
  mkdir -p /output
  cp -v ~/rpmbuild/RPMS/*/*.rpm /output/ || echo "No binary RPMs found"
  cp -v ~/rpmbuild/SRPMS/*.src.rpm /output/ || echo "No SRPM found"

  sign_rpms /output/*.rpm
  validate_signatures /output/*.rpm
}
