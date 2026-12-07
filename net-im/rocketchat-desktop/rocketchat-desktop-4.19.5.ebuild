# Copyright 2025 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

CHROMIUM_LANGS="
	af am ar bg bn ca cs da de el en-GB en-US es es-419 et fa fi fil fr gu he
	hi hr hu id it ja kn ko lt lv ml mr ms nb nl pl pt-BR pt-PT ro ru sk sl sr
	sv sw ta te th tr uk ur vi zh-CN zh-TW
"

inherit chromium-2 desktop xdg

DESCRIPTION="The Ultimate Open Source Web Chat Platform"
HOMEPAGE="https://rocket.chat"
SRC_URI="https://github.com/RocketChat/Rocket.Chat.Electron/archive/refs/tags/${PV}.tar.gz -> ${P}.tar.gz"

S=${WORKDIR}/Rocket.Chat.Electron-${PV}

LICENSE="
	MIT BSD BSD-2 BSD-4 AFL-2.1 Apache-2.0 Ms-PL GPL-2 LGPL-2.1 APSL-2
	unRAR OFL-1.1 CC-BY-SA-3.0 MPL-2.0 android public-domain all-rights-reserved
"
SLOT="0"
KEYWORDS="amd64"
RESTRICT="network-sandbox bindist mirror"

BDEPEND="
	>=net-libs/nodejs-22.13.1[ssl]
	sys-devel/gcc
	x11-libs/libX11
"
RDEPEND="
	!!net-im/rocketchat-desktop-bin
	>=app-accessibility/at-spi2-core-2.46.0:2
	dev-libs/expat
	dev-libs/glib:2
	dev-libs/nspr
	dev-libs/nss
	media-fonts/noto-emoji
	media-libs/alsa-lib
	media-libs/mesa
	net-print/cups
	sys-libs/glibc
	sys-apps/dbus
	x11-libs/cairo
	x11-libs/gtk+:3
	x11-libs/libX11
	x11-libs/libXcomposite
	x11-libs/libXdamage
	x11-libs/libXext
	x11-libs/libXfixes
	x11-libs/libXrandr
	x11-libs/libdrm
	x11-libs/libxcb
	x11-libs/libxkbcommon
	x11-libs/pango
"

PATCHES=(
	"${FILESDIR}/${PN}-4.19.5-download-no-dialog-open.patch"
	"${FILESDIR}/${PN}-4.19.5-tray-unread-counter-default.patch"
)

pkg_pretend() {
	chromium_suid_sandbox_check_kernel_config
}

src_prepare() {
	default

	# electron-builder пакует servers.json из extraResources, но в git-архиве
	# тега этого файла нет: он задаёт предзаполненный список серверов для
	# корпоративных сборок. Пустой объект даёт ровно то же поведение, что и
	# отсутствующий файл (loadAppServers в src/servers/main.ts ловит ошибку и
	# возвращает {}), но не даёт сборке упасть на копировании ресурса.
	echo '{}' > servers.json || die
}

# Проект пинит Berry-релиз через yarnPath в .yarnrc.yml (packageManager:
# yarn@4.6.0). Системный sys-apps/yarn в дереве — это 1.22 classic: он не понимает
# --immutable, не читает yarnPath, и к тому же блокируется строкой
# `corepack? ( !sys-apps/yarn )` у net-libs/nodejs. Поэтому запускаем релиз,
# который лежит в самом дереве.
yarn() {
	local yp
	yp=$(sed -n 's/^yarnPath:[[:space:]]*//p' "${S}/.yarnrc.yml" 2>/dev/null | head -1)
	[[ -n ${yp} && -f "${S}/${yp}" ]] ||
		die "в ${S}/.yarnrc.yml нет рабочего yarnPath (${yp:-пусто})"
	node "${S}/${yp}" "$@"
}

src_configure() {
	yarn install --immutable || die
}

src_compile() {
	# Единственный потребитель NODE_ENV в дереве — rollup.config.mjs:17
	# (process.env.NODE_ENV || 'development'), куда его передаёт и CI апстрима на
	# шаге Build app/. Для yarn install потребителей в дереве не найдено.
	export NODE_ENV=production
	yarn build || die
	# Вместо `yarn release` (он зовёт electron-builder с --publish onTagOrDraft и
	# со всем списком linux-таргетов из electron-builder.json) вызываем
	# electron-builder прямо: публикация релиза не нужна, из линуксовых целей
	# собираем только tar.gz, который и устанавливается ниже.
	yarn electron-builder --publish never --linux tar.gz --x64 || die
}

src_install() {
	#cleanup languages
	unpack "dist/rocketchat-${PV}-linux-x64.tar.gz"
	pushd "rocketchat-${PV}-linux-x64/locales" || die
	chromium_remove_language_paks
	popd || die

	#Actual install process starting
	# Иконки берутся из дерева апстрима: build/icons содержит ровно те размеры,
	# которые устанавливает эбилд (16/32/48/64/128/256/512). doicon именует
	# установленный файл по basename источника, поэтому раскладываем их под тем
	# именем, которое ждёт .desktop (Icon=rocketchat-desktop): иначе в тему лёг бы
	# hicolor/16x16/apps/16x16.png и панель осталась бы без иконки.
	local size icondir
	for size in 16 32 48 64 128 256 512; do
		icondir="${T}/hicolor/${size}x${size}/apps"
		mkdir -p "${icondir}" || die
		cp "${S}/build/icons/${size}x${size}.png" "${icondir}/rocketchat-desktop.png" || die
		doicon -s ${size} "${icondir}/rocketchat-desktop.png" || die
	done

	# Файл .desktop версионирован в FILES (класс окна 4.19.5 = rocket-chat, а у 4.3.0-r1
	# остаётся Rocket.Chat), но ставится под стабильным именем: иначе апгрейд оставляет
	# в меню осиротевшую запись, а закреплённые панельки теряют ссылку. У domenu опции
	# переименования нет (doins принимает аргументы как имена файлов), поэтому newins.
	insinto /usr/share/applications
	newins "${FILESDIR}"/rocketchat-desktop-${PV}.desktop rocketchat-desktop.desktop

	local DESTDIR="/opt/Rocket.Chat"

	pushd "rocketchat-${PV}-linux-x64" || die

	# С 4.11.1 (PR апстрима #3171) на место исполняемого файла кладётся bash-обёртка
	# выбора display server, а настоящий ELF называется rocketchat-desktop.bin.
	# В doexe обязана уехать именно rocketchat-desktop.bin: если её оставить только
	# в глобе *.bin ниже, ELF ставится через doins с 0644, и запуск обёртки даёт
	# «Отказано в доступе».
	exeinto "${DESTDIR}"
	doexe chrome-sandbox rocketchat-desktop rocketchat-desktop.bin *.so*

	insinto "${DESTDIR}"
	local f
	for f in *.pak *.bin *.json *.dat; do
		[[ ${f} == rocketchat-desktop.bin ]] || doins "${f}"
	done
	insopts -m0755
	doins -r locales resources

	# Автообновление в дистрибутивной сборке не работает: обновления ставит
	# portage, а leftover app-update.yml указывает апдейтер на GitHub-фид, где
	# лежат файлы поверх портиджевого дерева.
	rm -f "${ED}${DESTDIR}/resources/app-update.yml" || die

	# Chrome-sandbox requires the setuid bit to be specifically set.
	# see https://github.com/electron/electron/issues/17972
	fperms 4755 "${DESTDIR}"/chrome-sandbox

	dosym "${DESTDIR}"/rocketchat-desktop /opt/bin/rocketchat-desktop
	popd || die
}
