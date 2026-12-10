SHELL := /bin/bash -o pipefail
BASE_DIR := $(realpath $(dir $(realpath $(firstword $(MAKEFILE_LIST)))))
ENV_DIR = ${BASE_DIR}/var/etc
ETC_DIR = ${BASE_DIR}/etc
MODULES_DIR = ${BASE_DIR}/modules
DOCKER_HOST_BRIDGE := $(shell docker network inspect bridge -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}')
HOST_USER_GROUP_ID := $(shell echo $$(id -u):$$(id -g))
# the images use UTC, the containers get TZ from the stack env files
HOST_TIMEZONE ?= $(shell timedatectl show -p Timezone --value)

export BASE_DIR DOCKER_HOST_BRIDGE OAI_TRACER_ENABLE HOST_USER_GROUP_ID DEFAULT_ROUTE_IFACE_IP
# for $(shell), which does not get the exported variables
EXPORT_ENV = export BASE_DIR=${BASE_DIR} DOCKER_HOST_BRIDGE=${DOCKER_HOST_BRIDGE} HOST_USER_GROUP_ID=${HOST_USER_GROUP_ID} HOST_TIMEZONE=${HOST_TIMEZONE}

UEDB_ENV = ${ETC_DIR}/uedb.env
LOCAL_ENV = ${ETC_DIR}/local.env
O5GC_ENV = ${ENV_DIR}/base/o5gc.env
MAKE_ENV = MAKEFLAGS= make --no-print-directory -s ENV_DIR=${ENV_DIR}
get_env = $(shell env=$(or ${2},${O5GC_ENV}); $(MAKE_ENV) $${env}; source $${env}; echo $(foreach v,${1},$$${v}))

# thanks to https://news.ycombinator.com/item?id=11195539
help:  ## This help
	@awk -F ':|##' '/^[^\t].+?:.*?##/ {printf "\033[36m%-30s\033[0m %s\n", $$1, $$NF }' $(MAKEFILE_LIST)
	@${STACK_SH} list | awk 'NF > 1 { s = $$1; $$1 = "";                      \
	    printf "\033[36m%-30s\033[0m profiles:%s\n", "run-" s, $$0 }'

var/ssl/MOK.der:
	openssl req -nodes -new -x509 -newkey rsa:2048 -days 36500                \
	    -keyout var/ssl/MOK.priv -outform DER -out var/ssl/MOK.der -subj "/CN=o5gc"
	openssl x509 -inform der -in var/ssl/MOK.der -out var/ssl/MOK.pem
system-enroll-mok: var/ssl/MOK.der
	sudo mokutil --import $<
	@echo "--------------"
	@echo "Reboot system!"
	@echo "The device firmware should launch it's MOK manager and prompt to review the new key and confirm it's enrollment, using the one-time password."
	@echo "--------------"
system-test-mok: var/ssl/MOK.der
	sudo mokutil --test-key $<

DOCKER_SH = O5GC_REGISTRY=${O5GC_REGISTRY} ${BASE_DIR}/scripts/docker.sh
DOCKER_BUILD = ${DOCKER_SH} build
# $(call docker-build-remotely,hosts): make $@-at-<host> for the hosts
docker-build-remotely = $(MAKE) -j $(words ${1}) RUN_PARALLEL=1               \
    $(foreach host,${1},$@-at-${host})

DOCKER_RAN_HOSTS = $(sort $(call get_env,ENB_HOSTNAME GNB_HOSTNAME))
DOCKER_ALL_HOSTS = $(sort localhost ${DOCKER_RAN_HOSTS})

GIT_SUBMODULES = $(strip $(foreach m,$(wildcard modules/*),$(shell git config --file ${m}/.gitmodules --get-regexp path | awk -v m=${m} '{print m"/"$$2}')))

DOCKER_FILES_IGNORE += $(foreach m,${GIT_SUBMODULES},${m}/%)
DOCKER_FILES = $(filter-out ${DOCKER_FILES_IGNORE},$(shell find -L modules/*/docker/ -name *Dockerfile))

docker_image_ls = docker image ls o5gc/${1} --format table | (read h; echo "$$h"; LC_ALL=C sort)
docker-image-names = $(sort                                                   \
    $(shell echo ${1} | tr ' ' '\n' | cut -d '/' -f2-                         \
        | sed -E "s|.*/docker/(.*)/([^.]*).?Dockerfile|\1-\2|"                \
        | sed -E "s|/|-|" | sed -E "s|(.*)-$$|\1|"))
DOCKER_BUILD_ALL = $(addprefix docker-build-,$(filter-out                     \
    %-build-cacher %-base,$(call docker-image-names,${DOCKER_FILES})))
docker-build-all: clean build-cacher-restart docker-build-o5gc-base  ## Build all Docker images
	$(MAKE) ${PARALLEL_JOBS} RUN_PARALLEL=1 ${DOCKER_BUILD_ALL} pull-all-external-images
	$(MAKE) docker-cleanup docker-builder-cleanup
	$(call docker_image_ls,*)

pull-all-external-images:
	$(foreach img,$(filter-out o5gc/%,${IMAGES}),docker pull ${img};)

O5GC_REGISTRY ?= $(or $(call get_env,O5GC_REGISTRY),ghcr.io/open5gcube)
REGISTRY_IMAGES = $(filter-out ${REGISTRY_EXCLUDE},$(call docker-image-names, \
    $(filter $(patsubst %,modules/%/%,${DEFAULT_MODULES}),${DOCKER_FILES})))
registry-tags = $(or $(call image_versions,${1}),$(if $(filter o5gc-base,${1}),${O5GC_BASE_IMAGES},latest))
REGISTRY_TAGS = $(foreach img,${REGISTRY_IMAGES},$(addprefix ${img}:,$(call registry-tags,${img})))
REGISTRY_REFS = $(addprefix ${O5GC_REGISTRY}/,${REGISTRY_TAGS})
docker-push-all:  ## Push the local o5gc images to the registry
	${DOCKER_SH} push $(filter-out ${DOCKER_PUSH_SKIP},${REGISTRY_IMAGES})
docker-push-%:
	${DOCKER_SH} push $*
docker-pull-all:  ## Pull prebuilt o5gc images instead of building them
	${DOCKER_SH} pull ${REGISTRY_TAGS}
	$(call docker_image_ls,*)
docker-pull-%:
	${DOCKER_SH} pull $(addprefix $*:,$(call registry-tags,$*))

DOCKER_COMPOSE = $(EXPORT_ENV);                                               \
    export O5GC_STACK=$$(basename $${PWD});                                   \
    export MODULE=$$(realpath --relative-to=${BASE_DIR} $${PWD}|cut -d / -f2);\
    export ENV_FILE=${ENV_DIR}/$${MODULE}/$${O5GC_STACK}.env;                 \
    $(MAKE_ENV) -C ${BASE_DIR} $${ENV_FILE};                                  \
    docker compose --env-file=$${ENV_FILE}                                    \
        --file $$(ls | grep -E "docker-compose.yaml|services.yaml")           \
        --file ${ETC_DIR}/networks.yaml

STACK_FILES = $(wildcard modules/*/stacks/*/docker-compose.yaml)
STACKS = $(dir ${STACK_FILES})
IMAGES = $(eval IMAGES := $(sort $(foreach s,${STACKS},$(shell cd ${s}; $(DOCKER_COMPOSE) --profile '*' config --images))))${IMAGES}
image_versions = $(sort $(foreach i,$(filter o5gc/$1:%,${IMAGES}),$(shell echo ${i} | sed "s|o5gc/$1:\(.*\)|\1|")))

DEFAULT_MODULES = base o5gc
DEFAULT_MODULE_TARGET_FILES = $(foreach module,${DEFAULT_MODULES},modules/${module}/targets.mk)
MODULE_TARGET_FILES = ${DEFAULT_MODULE_TARGET_FILES} $(sort $(filter-out ${DEFAULT_MODULE_TARGET_FILES},$(wildcard modules/*/targets.mk)))
include ${MODULE_TARGET_FILES} tests/targets.mk

${ENV_DIR}/softue.env: ${UEDB_ENV}
	mkdir -p $(dir $@)
	source ${UEDB_ENV}; printf 'UE_SOFT_%s\n' MSIN=$${UE_SOFT_MSIN}           \
	    KEY=$${UE_SOFT_KEY} OPC=$${UE_SOFT_OPC} > $@
.SECONDEXPANSION:
${ENV_OVERRIDES_PATH}: ;
${ENV_DIR}/%.env:                                                             \
        ${ETC_DIR}/settings.env ${ETC_DIR}/networks.env ${ETC_DIR}/o5gc.env   \
        ${ENV_DIR}/softue.env ${LOCAL_ENV}                                    \
        $$(wildcard ${MODULES_DIR}/$$(firstword $$(subst /, ,$$*))/settings.env) \
        $$(wildcard ${MODULES_DIR}/$$(subst /,/stacks/,$$*)/settings.env)     \
        ${ENV_OVERRIDES_PATH} ${BASE_DIR}/Makefile
	mkdir -p $(dir $@)
	{ echo TZ=${HOST_TIMEZONE};                                               \
	  awk 'FNR==1 { print "\n\n#### " FILENAME "\n" } { print }'              \
	      $(filter-out ${BASE_DIR}/Makefile,$^); } > $@
	$(MAKE) --no-print-directory -s git-localenv-ignore

# git-localenv-ignore: git update-index --skip-worktree, no-ignore: --no-...
git-localenv-ignore git-localenv-no-ignore:
ifneq ($(shell id -u), 0)
	git -C ${BASE_DIR} rev-parse --is-inside-work-tree &>/dev/null &&         \
	git update-index --$(subst ignore,skip-worktree,$(subst git-localenv-,,$@)) \
	    ${LOCAL_ENV} ${UEDB_ENV}
endif

NON_DEFAULT_MODULES = $(filter-out $(foreach m,${DEFAULT_MODULES},modules/${m}/),$(dir $(wildcard modules/*/.)))
git-update-modules:
	for module in ${NON_DEFAULT_MODULES}; do                                  \
	    git -C $${module} pull --rebase;                                      \
	done

.xhost:
	xhost local:root

STACK_SH = ENV_DIR=${ENV_DIR} ${BASE_DIR}/scripts/stack.sh
# $(call run_stack,module,stack,profiles), $(call stop_stack,module,stack)
run_stack = ${STACK_SH} up ${2} ${3}
stop_stack = ${STACK_SH} down ${2}
# run-<stack>, run-<stack>-<profile> and stop-<stack> for the profiles that
# x-o5gc-profiles in the docker-compose.yaml of a stack lists: explicit
# targets, so that the bash completion knows them
STACK_TARGETS := $(shell awk 'sub(/^x-o5gc-profiles: */, "") {                \
    gsub(/[][,]/, " "); n = split(FILENAME, path, "/"); s = path[n - 1];      \
    printf "run-%s stop-%s", s, s;                                            \
    for (i = 1; NF > 1 && i <= NF; i++) printf " run-%s-%s", s, $$i;          \
    print "" }' ${STACK_FILES})
$(filter run-%,${STACK_TARGETS}): run-%: docker-cleanup
	${STACK_SH} up $*
$(filter stop-%,${STACK_TARGETS}): stop-%:
	${STACK_SH} down $*
list-stacks:  ## List the stacks and the profiles that run-<stack> starts
	@${STACK_SH} list

uhd_image_loader:  ##
	scripts/uhd_image_loader.sh

docker-cleanup docker-builder-cleanup: ${O5GC_ENV}  ## Cleanup old Docker related artifacts
	$(MAKE) $(foreach host,${DOCKER_ALL_HOSTS},$@-${host})
docker-cleanup-%:
	${DOCKER_SH} cleanup $*
docker-builder-cleanup-%:
	${DOCKER_SH} builder-cleanup $*

docker-purge-old-images:
	${DOCKER_SH} purge-old-images
	$(MAKE) docker-cleanup clean

docker-purge-all-images: build-cacher-stop webui-stop  ## purge all project related Docker images
	${DOCKER_SH} purge-all-images
	$(MAKE) docker-cleanup clean

clean:
	rm -f tests/.venv.build
	rm -rf var/etc/* var/tmp/*

system-install-all: systemd-install-unit system-install-docker                \
    system-install-python3-virtualenv tests-install-venv scripts-install-venv

systemd-install-unit:
	sudo ln -sfv ${PWD}/scripts/o5gc.service -t /etc/systemd/system
	sudo systemctl enable o5gc
	sudo ./scripts/startup.sh

systemd-startup-unit:
	sudo ./scripts/startup.sh

systemd-verfiy-unit:
	systemd-analyze verify ./scripts/o5gc.service

.system-install-docker-localhost:
	sudo modules/base/docker/o5gc/install-docker.sh all
.system-install-docker-%:
	scp modules/base/docker/o5gc/install-docker.sh $*:/tmp
	ssh -t $* sudo /tmp/install-docker.sh all
system-install-docker: ${O5GC_ENV}
	$(MAKE) $(foreach host,${DOCKER_ALL_HOSTS},.$@-${host})

system-install-python3-virtualenv:
	sudo apt update
	sudo apt install python3-virtualenv

scripts-install-venv: scripts/.venv.build
scripts-remove-venv:
	rm -rf scripts/.venv.build scripts/venv
scripts/.venv.build: scripts/requirements.txt
	test -d scripts/venv || virtualenv scripts/venv
	source scripts/venv/bin/activate; pip install -r $<
	@touch $@

ctop:
	docker run --rm --tty --interactive --name=ctop                           \
	    --volume /var/run/docker.sock:/var/run/docker.sock                    \
	  quay.io/vektorlab/ctop
lazydocker:
	docker run --rm --tty --interactive --name lazydocker                     \
	    --volume /var/run/docker.sock:/var/run/docker.sock                    \
	  lazyteam/lazydocker

lint:
	$(MAKE) --keep-going shellcheck yamllint codespell hadolint               \
	    dclint compose-config markdownlint actionlint space-end-check tests-lint

SHELLCHECK_IMAGE = koalaman/shellcheck:stable
YAMLLINT_IMAGE = cytopia/yamllint:latest
HADOLINT_IMAGE = hadolint/hadolint
DCLINT_IMAGE = zavoloklom/dclint
MARKDOWNLINT_IMAGE = markdownlint/markdownlint
ACTIONLINT_IMAGE = rhysd/actionlint
LINT_IMAGES = ${SHELLCHECK_IMAGE} ${YAMLLINT_IMAGE} ${HADOLINT_IMAGE}         \
              ${DCLINT_IMAGE} ${MARKDOWNLINT_IMAGE} ${ACTIONLINT_IMAGE}       \
              ${LYCHEE_IMAGE}
lint-update-images:
	$(foreach img,${LINT_IMAGES},docker pull ${img};)

SHELLCHECK_FILES = $(filter-out ${SHELLCHECK_FILES_IGNORE}, $(shell find modules/ etc/ scripts/ -name '*.sh'))
SHELLCHECK_FILES_IGNORE += $(foreach m,${GIT_SUBMODULES},${m}/%) %-healthcheck.sh %/wait-for-it.sh
SHELLCHECK_IGNORE = SC1091 SC2016 SC2046 SC3037 SC2086 SC2059 SC2155 SC2153   \
                    SC2291 SC3040 SC1090 SC2317 SC2329
shellcheck:
	@echo Running shellcheck
	@docker run --rm --volume="${PWD}:/mnt"                                   \
	    -e SHELLCHECK_OPTS="$(foreach rule,${SHELLCHECK_IGNORE},-e ${rule})"  \
	  ${SHELLCHECK_IMAGE} ${SHELLCHECK_FILES}

DC_FILES = ${STACK_FILES} $(shell find modules/*/docker/ -name services.yaml)
YAMLLINT_FILES = ${DC_FILES} etc/networks.yaml Doc/mkdocs.yml
yamllint:
	@echo Running yamllint
	@docker run --rm --volume="${PWD}:/data"                                  \
	  ${YAMLLINT_IMAGE}                                                       \
	    -s -c scripts/yamllint.yaml ${YAMLLINT_FILES}

HADOLINT_IGNORE = DL3003 DL3007 DL3008 DL3009 DL3013 DL3018 DL3059 DL4006     \
                  SC3010 SC3044 SC3045 SC3060 ${SHELLCHECK_IGNORE}
hadolint:
	@echo Running hadolint
	@docker run --rm --volume ${BASE_DIR}:${BASE_DIR}:ro                      \
	  ${HADOLINT_IMAGE} hadolint                                              \
	    $(foreach rule,${HADOLINT_IGNORE},--ignore ${rule}) $(addprefix ${BASE_DIR}/,${DOCKER_FILES})

dclint:
	@echo Running dclint
	@docker run --rm --volume ${BASE_DIR}:/app                                \
	  ${DCLINT_IMAGE} -c scripts/dclintrc ${DC_FILES}

compose-config:
	@echo Running docker compose config
	@$(foreach s,${STACKS},                                                   \
	    out=$$(cd ${s} && $(DOCKER_COMPOSE) --profile '*' config --quiet 2>&1) \
	        && [ -z "$${out}" ] || { echo "$${out}" | sed "s|^|${s}: |"; failed=1; };) \
	[ -z "$${failed}" ]

MD_FILES += ${BASE_DIR}/README.md $(filter-out ${BASE_DIR}/Doc/README.md,$(wildcard ${BASE_DIR}/Doc/*.md))
MD_IGNORE = ~MD001,~MD002,~MD022,~MD031,~MD032,~MD041
markdownlint:
	@echo Running markdownlint
	@docker run --rm -v ${BASE_DIR}:${BASE_DIR}                               \
	  ${MARKDOWNLINT_IMAGE}                                                   \
	    --rules ${MD_IGNORE} --style=$(BASE_DIR)/Doc/.mdl.style ${MD_FILES}

actionlint:
	@echo Running actionlint
	@docker run --rm --volume ${BASE_DIR}:${BASE_DIR}:ro                      \
	    --workdir ${BASE_DIR} ${ACTIONLINT_IMAGE}

CODESPELL_FILES += $(shell find etc/ -name *.env) ${DOCKER_FILES} ${MD_FILES} \
                   ${SHELLCHECK_FILES} ${YAMLLINT_FILES} ${DC_FILES} Makefile
CODESPELL_IGNORE_WORDS = ue,ues,leas,bund,te
codespell: scripts-install-venv
	@echo Running codespell
	@source scripts/venv/bin/activate;                                        \
	codespell -L ${CODESPELL_IGNORE_WORDS} ${CODESPELL_FILES}

LYCHEE_IMAGE = lycheeverse/lychee
linkcheck-noredirects: LINKCHECK_OPTS = --max-redirects 0
linkcheck linkcheck-noredirects: Documentation-stacks-svg
	@echo Running lychee
	@docker run --rm --volume ${BASE_DIR}:${BASE_DIR}:ro                      \
	    --workdir ${BASE_DIR} $(if ${GITHUB_TOKEN},--env GITHUB_TOKEN)        \
	  ${LYCHEE_IMAGE} --no-progress --verbose --root-dir ${BASE_DIR}          \
	    ${LINKCHECK_OPTS} ${MD_FILES}

space-end-check:
	@echo "check for files that do not end with a newline"
	@! rg -g '!*.svg' -Ul '[^\n]\z' . || false
	@echo "check for files with trailing whitespaces"
	@! grep -n '[[:blank:]]$$' ${CODESPELL_FILES}

print-%:
	@echo '$*=$($*)'

PARALLEL_JOBS = $(or $(filter -j%,${MAKEFLAGS}),-j2)
ifneq (${RUN_PARALLEL},1)
.NOTPARALLEL:
endif
