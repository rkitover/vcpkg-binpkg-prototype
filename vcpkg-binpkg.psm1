add-type -assembly 'System.IO.Compression.FileSystem'
        
function check_env {
    if (-not $env:VCPKG_ROOT) {
        write-error -ea stop 'The VCPKG_ROOT environment variable must be set.'
    }

    $global:vcpkg = join-path $env:VCPKG_ROOT $(
        if ($iswindows) { 'vcpkg.exe' } else { 'vcpkg' }
    )
}

function add_zip_entry([io.compression.ziparchive]$zip, [io.fileinfo]$file, $entry) {
    [io.compression.zipfileextensions]::createentryfromfile(
        $zip, $file, $entry,
        [io.compression.compressionlevel]::optimal
    ) > $null
}

function read_files([io.fileinfo]$file_list) {

    return get-content $file_list `
       | %{ "./installed/$_" } `
       | ?{ test-path -pathtype leaf $_ -ea ignore }
}

function read_db {
    param(
        [array]$db_lines
    )

    $entry = [ordered]@{}

    foreach ($line in $db_lines) {
        if ($line -match '^$') {
            if ($entry.count) { $entry }
            $entry = [ordered]@{}
        }
        elseif ($line -match '^([^:]+): +(.+) *$') {
            $entry[$matches[1]] = $matches[2];
        }
    }

    # There may not be a blank line at the end of the file.
    if ($entry.count) { $entry }
}

function find_port_dir([string]$pkg) {
    # Check overlay ports first.
    if ($env:VCPKG_OVERLAY_PORTS) {
        $sep = if ($iswindows) { ';' } else { ':' }
        foreach ($overlay in ($env:VCPKG_OVERLAY_PORTS -split [regex]::escape($sep) | ? length)) {
            $candidate = join-path $overlay $pkg
            if (test-path -pathtype container $candidate) {
                return $candidate
            }
        }
    }

    $main = join-path $env:VCPKG_ROOT "ports/$pkg"
    if (test-path -pathtype container $main) {
        return $main
    }

    return $null
}

function read_port_manifest([string]$pkg) {
    $port_dir = find_port_dir $pkg
    if (-not $port_dir) { return $null }

    $manifest_path = join-path $port_dir 'vcpkg.json'
    if (-not (test-path -pathtype leaf $manifest_path)) { return $null }

    $content = get-content -raw $manifest_path
    try { return $content | convertfrom-json }
    catch {
        write-warning "read_port_manifest: failed to parse $manifest_path`: $_"
        return $null
    }
}

# Build a map of dep_name -> $true/$false (host_dep) for the given feature of
# a parsed vcpkg.json manifest. Returns an empty hashtable if the manifest is
# missing or doesn't list the feature.
function dep_host_map($manifest, [string]$feature) {
    $map = @{}
    if (-not $manifest) { return $map }

    $deps = if (-not $feature) {
        $manifest.dependencies
    } elseif ($manifest.PSObject.Properties['features'] -and $manifest.features.PSObject.Properties[$feature]) {
        $manifest.features.$feature.dependencies
    }

    # A manifest can name the same dependency more than once, and only one of
    # those entries need carry "host": true -- qtbase lists itself as a host
    # dependency for moc and then again, platform-gated, for the target. The
    # map is keyed by name, so OR the flags together rather than letting the
    # last entry win and drop the host build off the port that needs it.
    foreach ($d in $deps) {
        if ($d -is [string]) {
            $map[$d] = ($map[$d] -eq $true)
        } elseif ($d.PSObject.Properties['name']) {
            $is_host = $false
            if ($d.PSObject.Properties['host']) { $is_host = [bool]$d.host }
            $map[$d.name] = $is_host -or ($map[$d.name] -eq $true)
        }
    }

    return $map
}

# Wraps a single dependency entry from a status file's Depends field as a
# PSCustomObject that stringifies to the original dep string but exposes a
# boolean host_dep property sourced from the port's vcpkg.json.
function make_dep_object([string]$dep_string, [bool]$host_dep) {
    $obj = [pscustomobject]@{
        host_dep = $host_dep
    }
    $obj | add-member -membertype noteproperty -name _str -value $dep_string
    $obj | add-member -membertype scriptmethod -name ToString -value { $this._str } -force
    return $obj
}

function read_status_file {
    [array]$entries = read_db(get-content (join-path $env:VCPKG_ROOT installed/vcpkg/status) -ea ignore)

    # Cache parsed port manifests across status entries (one port can have
    # several entries — one per feature).
    $manifest_cache = @{}

    foreach ($entry in $entries) {
        if (-not $entry.contains('Feature')) {
            $entry['Feature'] = ''
        }

        if (-not $entry.Depends) { continue }

        $pkg = $entry.Package
        if (-not $manifest_cache.contains($pkg)) {
            $manifest_cache[$pkg] = read_port_manifest $pkg
        }
        $host_map = dep_host_map $manifest_cache[$pkg] $entry.Feature

        $entry.Depends = @(foreach ($dep in ($entry.Depends -split ', ' | ? length)) {
            # Match by base name (strip [features] and any :triplet suffix).
            $base = $dep -replace '\[[^\]]*\]','' -replace ':.*$',''
            $is_host = if ($host_map.contains($base)) { $host_map[$base] } else { $false }
            make_dep_object $dep $is_host
        })
    }

    # Second pass: for each package, collect the union of dep base names marked
    # host_dep across core and all features, then propagate host_dep=$true to
    # every occurrence of those dep names across all features.  This handles
    # manifests that are inconsistent — e.g. marking a dep host in one feature
    # but not in another.
    $pkg_host_bases = @{}

    foreach ($entry in $entries) {
        if (-not $entry.Depends) { continue }
        $pkg = $entry.Package
        foreach ($dep in $entry.Depends) {
            if ($dep.host_dep) {
                $base = "$dep" -replace '\[[^\]]*\]','' -replace ':.*$',''
                if (-not $pkg_host_bases.contains($pkg)) { $pkg_host_bases[$pkg] = @{} }
                $pkg_host_bases[$pkg][$base] = $true
            }
        }
    }

    foreach ($entry in $entries) {
        if (-not $entry.Depends) { continue }
        $host_bases = $pkg_host_bases[$entry.Package]
        if (-not $host_bases) { continue }
        foreach ($dep in $entry.Depends) {
            if ($dep.host_dep) { continue }
            $base = "$dep" -replace '\[[^\]]*\]','' -replace ':.*$',''
            if ($host_bases.contains($base)) { $dep.host_dep = $true }
        }
    }

    return $entries
}

function write_status_file {
    param(
        [array]$entries
    )

    $entries | %{
        foreach ($key in $_.keys) {
            if (-not ($key -eq 'Feature' -and -not $_[$key])) {
                $value = $_[$key]
                # Depends may have been wrapped by read_status_file as an
                # array of dep PSCustomObjects — re-join them as the
                # comma-separated string format the status file expects.
                if ($key -eq 'Depends' -and $value -is [array]) {
                    $value = ($value | %{ $_.ToString() }) -join ', '
                }
                "${key}: " + $value
            }
        }
        ''
    } | set-content (join-path $env:VCPKG_ROOT installed/vcpkg/status)
}

function read_port_control_file([string]$package) {
    $entry = [ordered]@{}

    [array]$entries = read_db(get-content (join-path $env:VCPKG_ROOT ports/$package/CONTROL))

    [array]$control = foreach ($entry in $entries) {
        [ordered]@{
            'Feature'     = $entry.Feature;
            'Description' = $entry.Description;
            'Depends'     = $entry['Build-Depends'];
        }
    }

    $control
}

# Write a package's metadata member as plain UTF-8 with no byte order mark.
#
# These were written with `> $file`, which is Out-File, which is UTF-16LE with
# a BOM under Windows PowerShell and UTF-8 under PowerShell 7 -- so the same
# package came out differently depending on which one packed it, and a CONTROL
# member of fifteen ASCII characters took thirty-four bytes. Nothing has read
# one wrong yet only because both readers here are StreamReader, which sniffs
# the mark; anything else looking inside a package would get UTF-16 and no
# warning.
#
# LF rather than the platform's newline, for the same reason: what goes in a
# package should not depend on where it was packed. Both readers take a
# carriage return or not, and a package written either way still reads.
#
# No lines is an empty file rather than a bare newline: the SYMLINKS member is
# added only when the file has something in it, and a newline would put an
# empty one in every package that has no links.
function write_pkg_member([string]$path, [string[]]$lines) {
    $text = $(if ($lines) { ($lines -join "`n") + "`n" } else { '' })

    [IO.File]::WriteAllText($path, $text, (new-object Text.UTF8Encoding $false))
}

function WriteVcpkgPkgZip {
    param(
        [validatescript({
            if ($_ -notmatch ':') { throw 'Package must be of the form <pkg>:<triplet>' }
            return $true
        })]
        [string]$qualified_package
    )

    check_env

    ($pkg, $triplet) = $qualified_package -split ':'

    $cwd = $PWD

    # Only the installed entry. vcpkg leaves a "purge ok not-installed"
    # paragraph behind for every version it ever removed, so a port whose
    # version churns accumulates them -- wxwidgets:x86-mingw-static on the
    # nightly builder had nine beside the live one. Unfiltered, $pkg_ver below
    # comes back an array, the .list path interpolates to
    # "wxwidgets_3.3.4-9 3.3.4-8 ..._x86-mingw-static.list", nothing resolves,
    # and an installed port reports itself as not installed. The CONTROL file
    # written further down iterates these too, so the filter keeps the dead
    # versions' metadata out of the zip as well.
    $status_entries = read_status_file | ?{
        $_.Package -eq $pkg -and $_.Architecture -eq $triplet -and
        $_.Status -eq 'install ok installed'
    }

    $pkg_ver = $status_entries | ?{ -not $_.Feature } | % Version

    pushd $env:VCPKG_ROOT
    
    if (-not ($file_list = file_list $pkg $pkg_ver $triplet)) {
        write-error -ea stop "${pkg}:$triplet is not installed"
    }

    $files = read_files $file_list

    # Make CONTROL file.
    $control_file = new-temporaryfile

    write_pkg_member $control_file @(&{foreach ($entry in $status_entries) {
        "Feature: " + $entry.Feature

        foreach ($key in 'Version', 'Depends', 'Abi', 'Description') {
            $value = $entry[$key]
            if ($key -eq 'Depends' -and $value -is [array]) {
                # Serialize dep objects; host deps get a ${HOST} triplet so
                # the CONTROL file is portable across host architectures.
                $value = ($value | %{
                    if ($_.host_dep) { ("$_" -replace ':.*$','') + ':${HOST}' }
                    else             { "$_" }
                }) -join ', '
            }
            "${key}: " + $value
        }

        if ($entry.contains('Port-Version')) {
            "Port-Version: " + $entry['Port-Version']
        }

        ''
    }})
    
    $zip_file = (split-path -leaf $file_list) -replace '\.list$',''
    
    if ($revision = ($status_entries | ?{ -not $_.feature })['Port-Version']) {
        $zip_file = $zip_file -replace '^([^_]+)_([^_]+)_',('${1}_$2' + "-r${revision}_")
    }
    
    $zip_file  = join-path $cwd ($zip_file + '.zip')

    "Creating $zip_file..."

    add-type -assembly 'System.IO.Compression.FileSystem'

    [System.IO.Directory]::SetCurrentDirectory($env:VCPKG_ROOT)

    if (test-path $zip_file) { remove-item $zip_file }

    $zip = [System.IO.Compression.ZipFile]::Open(
        $zip_file,
        [System.IO.Compression.ZipArchiveMode]::Create
    )

    add_zip_entry $zip $control_file 'CONTROL'

    add_zip_entry $zip $file_list $file_list

    $symlinks_file = new-temporaryfile

    write_pkg_member $symlinks_file @(&{foreach ($file in $files) {
        if ($link_target = (gi $file -ea ignore).linktarget) {
            $file
            $link_target
            continue
        }

        add_zip_entry $zip $file $file
    }})

    if ((gi $symlinks_file).length -gt 0) {
        add_zip_entry $zip $symlinks_file 'SYMLINKS'
    }

    $zip.dispose()

    popd

    remove-item $control_file
    remove-item $symlinks_file

    'done.'
}

function file_list([string]$package, [string]$version, [string]$triplet) {
    (resolve-path -relative `
        installed/vcpkg/info/${package}_${version}_${triplet}.list -ea ignore `
    ) -replace '\\', '/'
}

function RemoveVcpkgPkg {
    param(
        [validatescript({
            if ($_ -notmatch ':') { throw 'Package must be of the form <pkg>:<triplet>' }
            return $true
        })]
        [string]$qualified_package
    )

    check_env

    ($pkg, $triplet) = $qualified_package -split ':'

    # Installed entries only, as in WriteVcpkgPkgZip: stale purge paragraphs
    # otherwise make this an array and the .list lookup below miss.
    $pkg_ver = read_status_file | ?{
        $_.Package -eq $pkg -and $_.Architecture -eq $triplet -and -not $_.Feature -and
        $_.Status -eq 'install ok installed'
    } | % Version

    pushd $env:VCPKG_ROOT

    if (-not ($file_list = file_list $pkg $pkg_ver $triplet)) {
        write-error -ea stop "${pkg}:$triplet is not installed"
    }

    "Removing ${pkg}:$triplet..."

    foreach ($file in (read_files $file_list)) {
        ri $file
    }

    ri $file_list

## TODO: Currently missing dependencies cause vcpkg to consider the database
## corrupt.
#
#    $entries = read_status_file | where-object {
#    -not ($_['Package'] -eq $pkg -and $_['Architecture'] -eq $triplet)
#    }
#
#    write_status_file $entries

    popd

    'done.'
}

function read_control($zip) {
    $zip_path = $zip
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zip)
    $zip.entries | ?{ $_.fullname -eq 'CONTROL' } | %{
        $control_text = (new-object System.IO.StreamReader($_.Open())).ReadToEnd()
    }
    $zip.dispose()

    # Resolve the ${HOST} placeholder written for host deps at pack time.
    if ($control_text -match '\$\{HOST\}') {
        if ((split-path -leaf $zip_path) -match '^[^_]+_[^_]+_(.+)\.zip$') {
            $control_text = $control_text -replace '\$\{HOST\}', (host_triplet $matches[1])
        }
    }

    $entries = read_db($control_text -split '\r?\n')

    # Backward compat: old packages were packed with "Feature: core" for the
    # main entry. The real status file has no Feature line there at all, so drop
    # the key rather than emptying it: an empty string and a missing key compare
    # unequal, and what compares them is what decides whether the entry already
    # exists or has to be added.
    foreach ($entry in $entries) {
        if ($entry['Feature'] -eq 'core' -or $entry['Feature'] -eq '') {
            $entry.remove('Feature')
        }
    }

    $entries
}

function read_symlinks($zip) {
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zip);
    $zip.entries | ?{ $_.fullname -eq 'SYMLINKS' } | %{
        $symlinks_text = (new-object System.IO.StreamReader($_.Open())).ReadToEnd()
    }
    $zip.dispose()

    $symlinks_text -split '\r?\n' | ? length
}

function order_zips_by_depends {
    $zips = [ordered]@{}

    foreach ($pkg in $input) {
        $control = read_control $pkg
        (split-path -leaf $pkg) -match '^[^_]+_[^_]+_(.+)\.zip$' > $null
        $triplet = $matches[1]
        # Collect deps from ALL features, not just core.
        $all_deps = @()
        foreach ($entry in $control) {
            if ($entry.depends) {
                $all_deps += ($entry.depends -split ', ') | ? length
            }
        }
        $zips[$pkg] = $all_deps | %{ if (-not ($_ -match ':')) { "${_}:$triplet" } else { $_ } }
    }
    
    $ordered  = [ordered]@{}
    $visiting = [ordered]@{}

    while ($zips.count) {
        $pkg = $zips.getenumerator() | select -first 1 | % key
        
        $resolve = {
            param($pkg)

            # Stop at a package already being resolved further up the stack.
            # Collecting dependencies from every feature makes cycles -- the
            # freetype/harfbuzz pair is the usual one -- and $ordered is not
            # marked until the walk below returns, so without this the cycle
            # recurses until PowerShell gives up with a call depth overflow.
            # Whichever member the walk entered by is ordered first; the rest
            # are picked up by the loop outside.
            if ($visiting.contains($pkg) -or $ordered.contains($pkg)) { return }

            $visiting[$pkg] = $true

            (split-path -leaf $pkg) -match '^([^_]+)_[^_]+_(.+)\.zip$' > $null
            $pkg_name,$pkg_triplet = $matches[1,2]
            
            $zips[$pkg] | ?{ $_ -ne "${pkg_name}:${pkg_triplet}" } | %{
                $_ -match '^([^:]+):(.*)' > $null
                $dep_name,$triplet = $matches[1,2]
            
                @($zips.keys) | ?{
                    (split-path -leaf $_) -match "^${dep_name}_[^_]+_${triplet}\.zip" `
                    -and -not $ordered.contains($_)
                }
            } | %{ &$resolve $_ }

            $visiting.remove($pkg)
            $ordered[$pkg] = $true
            $zips.remove($pkg)
        }
        
        &$resolve $pkg
    }
    
    $ordered.keys
}

function missing_deps_in_zips {
    $pkgs = [ordered]@{}

    $default_triplet = $null

    foreach ($pkg in $input) {
        $control = read_control $pkg
        (split-path -leaf $pkg) -match '^([^_]+)_[^_]+_(.+)\.zip$' > $null
        $pkg_name = $matches[1]
        $triplet  = $matches[2]
        if (-not $default_triplet) { $default_triplet = $triplet }
        # Collect deps from ALL features, not just core.
        $all_deps = @()
        foreach ($entry in $control) {
            if ($entry.depends) {
                $all_deps += ($entry.depends -split ', ') | ? length
            }
        }
        $pkgs["${pkg_name}:${triplet}"] = $all_deps | %{ if (-not ($_ -match ':')) { "${_}:$triplet" } else { $_ } }
    }

    $missing = [ordered]@{}

    foreach ($pkg in $pkgs.keys) {
        $deps = $pkgs[$pkg]

        if (-not $deps) { continue }

        foreach ($dep in $deps) {
            if ($dep -notmatch ':') {
                $dep = "${dep}:${default_triplet}"
            }

            # Skip self-references (feature deps on own package), which are
            # the same port *and* the same triplet. The same port for another
            # triplet is a host dependency on itself -- icu:arm64-android needs
            # icu:x64-linux to cross-build its data -- and has to be reported.
            #
            # The name this compared against came from `($pkg_name) = $pkg
            # -split ':'`, which assigns the whole array rather than its first
            # element, so the test never matched and the filter never did
            # anything. It happened not to matter: a genuine self-reference is
            # in $pkgs by definition and so was never reported missing either.
            if ($dep -eq $pkg) { continue }

            if (-not $pkgs.contains($dep)) {
                $missing[$dep] = $true
            }
        }
    }

    $missing.keys
}

function ListMissingDepsInZipsDir($zips) {
    if (-not $zips) {
        $zips = join-path $env:VCPKG_ROOT 'ports'
    }

    if (-not (test-path -pathtype container $zips)) {
        write-error -ea stop "Directory $zips does not exist."
    }

    $zips = resolve-path $zips

    gci $zips -filter '*.zip' | % fullname | missing_deps_in_zips
}

function PruneIncompleteZips($zips_dir) {
    check_env

    if (-not $zips_dir) { $zips_dir = '.' }

    if (-not (test-path -pathtype container $zips_dir)) {
        write-error -ea stop "Directory $zips_dir does not exist."
    }

    $zips_dir = resolve-path $zips_dir

    $status_entries = read_status_file | ?{ $_.status -eq 'install ok installed' }

    # Build a virtual set of packages, removing incomplete ones iteratively
    # until stable. Only outputs the list — does not delete files.
    $remaining = [ordered]@{}

    foreach ($zip in (gci $zips_dir -filter '*.zip' | % fullname)) {
        $control = read_control $zip
        (split-path -leaf $zip) -match '^([^_]+)_[^_]+_(.+)\.zip$' > $null
        $pkg_name = $matches[1]
        $triplet  = $matches[2]

        $all_deps = @()
        foreach ($entry in $control) {
            if ($entry.depends) {
                $all_deps += ($entry.depends -split ', ') | ? length
            }
        }

        $qualified_deps = $all_deps | %{
            if (-not ($_ -match ':')) { "${_}:$triplet" } else { $_ }
        } | ?{
            # Same port and same triplet is a self-reference; the same port for
            # another triplet is a host dependency, and calling it satisfied
            # lets an incomplete set through to vcpkg's database.
            $_ -ne "${pkg_name}:${triplet}"
        }

        $remaining["${pkg_name}:${triplet}"] = @{
            zip  = split-path -leaf $zip
            deps = @($qualified_deps)
        }
    }

    $incomplete = @()

    while ($true) {
        $to_remove = @()

        foreach ($pkg in @($remaining.keys)) {
            foreach ($dep in $remaining[$pkg].deps) {
                if ($dep -notmatch '^([^:]+):(.+)$') { continue }
                $dep_name    = $matches[1]
                $dep_triplet = $matches[2]

                if ($remaining.contains($dep)) { continue }

                if ($status_entries | ?{
                    $_.package -eq $dep_name -and $_.architecture -eq $dep_triplet
                }) { continue }

                $to_remove += $pkg
                break
            }
        }

        if (-not $to_remove.count) { break }

        foreach ($pkg in $to_remove) {
            $incomplete += $remaining[$pkg].zip
            $remaining.remove($pkg)
        }
    }

    $incomplete
}

function native_arch {
    switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
        'Arm64' { return 'arm64' }
        'X64'   { return 'x64' }
        default { return 'x64' }
    }
}

function host_triplet([string]$target_triplet) {
    $arch = native_arch
    if ($iswindows) { return "$arch-windows" }
    if ($islinux)   { return "$arch-linux" }
    if ($ismacos)   { return "$arch-osx" }
    return $target_triplet -replace '(-static|-dynamic|-release|-md)',''
}

function get_pkg_deps([string[]]$qualified_packages) {
    # Accept comma- and/or space-separated packages.
    $packages = $qualified_packages -split '[,\s]+' | ? length

    if (-not $packages) {
        write-error -ea stop 'At least one package of the form <pkg>:<triplet> is required'
    }

    foreach ($qp in $packages) {
        if ($qp -notmatch ':') {
            write-error -ea stop "Package '$qp' must be of the form <pkg>:<triplet>"
        }
    }

    $status_file = read_status_file

    $target_deps = [ordered]@{}
    $host_deps   = [ordered]@{}

    foreach ($qualified_package in $packages) {
        ($pkg, $triplet) = $qualified_package -split ':'

        $status_entries = $status_file | ?{
            $_.Package -eq $pkg -and $_.Architecture -eq $triplet -and $_.Status -eq 'install ok installed'
        }

        if (-not $status_entries) {
            write-error -ea stop "${pkg}:$triplet is not installed"
        }

        $host = host_triplet $triplet

        foreach ($entry in $status_entries) {
            if (-not $entry.Depends) { continue }

            foreach ($dep_obj in $entry.Depends) {
                # The dep object stringifies to its original Depends entry.
                # Strip feature qualifiers like [feature1, feature2].
                $dep = "$dep_obj" -replace '\[[^\]]*\]',''

                # host_dep was sourced from the port's vcpkg.json by
                # read_status_file.
                $is_host = $dep_obj.host_dep

                if ($dep -notmatch ':') {
                    $dep_triplet = if ($is_host) { $host } else { $triplet }
                    $dep = "${dep}:$dep_triplet"
                }

                # Skip self-references (feature deps on own package), which
                # are the same port *and* the same triplet. A dependency on
                # your own port for a different triplet is not one: that is
                # what a host dependency on yourself looks like --
                # qtbase:arm64-android needs qtbase:x64-linux so moc and
                # androiddeployqt can run -- and dropping it loses the host
                # toolchain the cross build is built with.
                if ($dep -eq "${pkg}:$triplet") { continue }

                if ($is_host) {
                    $host_deps[$dep] = $true
                } else {
                    $target_deps[$dep] = $true
                }
            }
        }
    }

    @{
        target = $target_deps
        host   = $host_deps
    }
}

function VcpkgListDeps {
    param(
        [parameter(valuefromremainingarguments=$true)]
        [string[]]$qualified_packages
    )

    check_env

    $deps = get_pkg_deps $qualified_packages
    $deps.target.keys
    $deps.host.keys
}

function VcpkgListHostDeps {
    param(
        [switch]$Direct,

        [parameter(valuefromremainingarguments=$true)]
        [string[]]$qualified_packages
    )

    check_env

    $direct_host_deps = (get_pkg_deps $qualified_packages).host

    # -Direct stops at what the named packages themselves require on the host.
    # The closure below is the right answer for a host that has to build those
    # tools from nothing, and the wrong one for a host that already has them:
    # a Qt in the set drags its whole desktop stack in behind it.
    if ($Direct) {
        return $direct_host_deps.keys | %{ ($_ -split ':')[0] }
    }

    # Recursively collect transitive host deps. Once a package is a host
    # dep, every package it depends on must also be present on the host
    # (so it can run), so we follow all dependency edges inside the
    # host-dep graph — not just those flagged host_dep.
    $status_file = read_status_file
    $visited     = @{}

    $visit = $null
    $visit = {
        param($qp)
        ($dep_pkg, $dep_triplet) = $qp -split ':'

        $status_file | ?{
            $_.Package      -eq $dep_pkg     -and
            $_.Architecture -eq $dep_triplet -and
            $_.Status       -eq 'install ok installed'
        } | %{
            if (-not $_.Depends) { return }
            foreach ($dep_obj in $_.Depends) {
                $transitive = "$dep_obj" -replace '\[[^\]]*\]',''
                if ($transitive -notmatch ':') {
                    $transitive = "${transitive}:$dep_triplet"
                }
                if ($transitive -eq "${dep_pkg}:$dep_triplet") { continue }
                if (-not $visited[$transitive]) {
                    $visited[$transitive] = $true
                    &$visit $transitive
                }
            }
        }
    }

    foreach ($dep in $direct_host_deps.keys) {
        if (-not $visited[$dep]) {
            $visited[$dep] = $true
            &$visit $dep
        }
    }

    # Strip the triplet — host deps are all for the host tool architecture.
    $visited.keys | %{ ($_ -split ':')[0] }
}

function InstallVcpkgPkgZip($zips) {
    check_env
    
# Relaunch as an elevated process for default VS vcpkg.
    if ((convert-path $env:VCPKG_ROOT) -match 'C:\\Program Files\\Microsoft Visual Studio\\') {
        if (-not ([security.principal.windowsprincipal] [security.principal.windowsidentity]::getcurrent() `
            ).isinrole([security.principal.windowsbuiltInrole]::administrator) `
        ) {
            'Elevation is required for writing to the default VS vcpkg, please confirm the following UAC prompt...'
            $pwsh = [diagnostics.process]::getcurrentprocess().mainmodule.filename
            start-process -wait -verb runas `
                $pwsh '-noprofile', '-executionpolicy', 'bypass', '-command', `
                    "sl '$pwd'; import-module '$pscommandpath'; `$env:VCPKG_ROOT = '$env:VCPKG_ROOT'; vcpkg-instpkg $zips"
            return
        }
    }

    if (test-path -pathtype leaf $zips) {
        $zips = @((resolve-path $zips).path)
    }
    else {
        # Filter out packages with incomplete dependencies.
        $incomplete = PruneIncompleteZips $zips
        $zips = gci $zips -filter '*.zip' | % fullname | ?{
            (split-path -leaf $_) -notin $incomplete
        } | order_zips_by_depends
    }

    if (-not $zips) {
        write-error -ea stop 'No packages to install'
    }

    foreach ($zip_file in $zips) {
        ($pkg, $version, $triplet) = ((split-path -leaf $zip_file) -replace '\.zip$','') -split '_'

        # Parse revision (Port-Version)
        $revision = $null
        if ($version -match '(.*)-r(\d+)$') {
            $version,$revision = $matches[1,2]
        }

        $status_entries  = read_status_file
        $control_entries = read_control  $zip_file
        $symlinks        = read_symlinks $zip_file

        # Install build deps

        $host_triplet = host_triplet $triplet

        $deps = $control_entries | ?{ -not $_.feature } | %{ $_.depends -split ', ' | ? length } | ?{
            $_ -match ':' -and ($_ -split ':')[-1] -eq $host_triplet
        }

        foreach ($build_dep in $deps) {
            $build_dep -match '^([^:]+):?(.*)' > $null
            $build_dep,$build_dep_triplet = $matches[1,2]

            if (-not $build_dep_triplet) { $build_dep_triplet = $host_triplet }

            # A package is not its own build dependency. A port that declares a
            # host dependency on itself -- icu and libcap both do, to build
            # their data and their tools -- resolves it to itself whenever the
            # host triplet is the target triplet, and it is never installed at
            # this point because installing it is what we are here to do. So
            # vcpkg was asked for it and built from source the very package
            # about to be unpacked.
            if ($build_dep -eq $pkg -and $build_dep_triplet -eq $triplet) { continue }

            if (-not ($status_entries | ?{ $_.package -eq $build_dep -and $_.architecture -eq $build_dep_triplet })) {
                "Installing build dependency ${build_dep}:$build_dep_triplet for $zip_file..."
                &$vcpkg install --allow-unsupported --host-triplet $host_triplet "${build_dep}:$build_dep_triplet"
                # status db is only fully written on next operation, so do a dummy operation
                &$vcpkg install nonexistent *> $null
                # update status db after install
                $status_entries  = read_status_file
            }
        }

        pushd $env:VCPKG_ROOT

        # The version installed, not the one arriving. On an upgrade they
        # differ, and a file list under the arriving version does not exist yet,
        # so the old install was never removed: its files stayed as whatever the
        # new package did not overwrite, and its info/*.list stayed with them.
        $installed_version = $status_entries | ?{
            $_.Package -eq $pkg -and $_.Architecture -eq $triplet -and -not $_.Feature
        } | % Version | select-object -first 1

        if ($installed_version -and (file_list $pkg $installed_version $triplet)) {
            RemoveVcpkgPkg "${pkg}:$triplet"
        }

        "Installing $zip_file..."

        [io.directory]::setcurrentdirectory($env:VCPKG_ROOT)

        $zip = [io.compression.zipfile]::openread($zip_file);

        foreach ($entry in $zip.entries) {
            if ($entry.fullname -notmatch '^(CONTROL|SYMLINKS)$') {
                $dirname = split-path -parent $entry.fullname

                if (-not (test-path $dirname)) {
                    ni -it dir $dirname > $null
                }

                [io.compression.zipfileextensions]::extracttofile(
                    $entry,
                    $entry.fullname,
                    $true
                )

                # ExtractToFile stamps the file with the entry's time, which is
                # when the package was built on the server rather than when it
                # arrived here. Everything downstream of an install compares
                # mtimes: a build tree started after that build but before this
                # install sees headers older than the objects compiled against
                # the ones they just replaced, finds nothing to do, and links
                # the new libraries against objects whose ABI has moved out
                # from under them. Nothing reports it -- the build is quiet and
                # the program crashes. Stamp it with the time it landed.
                (gi -literalpath $entry.fullname).lastwritetime = get-date
            }
        }

        for ($i = 0; $i -lt $symlinks.length; $i += 2) {
            $link   = $symlinks[$i]
            $target = $symlinks[$i+1]

            $link_dir = split-path -parent $link

            if (-not $link_dir) { $link_dir = '.' }

            # Symlinks are not zip entries, so the loop above never created a
            # directory whose only contents are symlinks. dbus ships its
            # systemd unit .wants directories exactly that way.
            if (-not (test-path $link_dir)) {
                ni -it dir $link_dir > $null
            }

            ni -it sym $link -tar $target -ea ignore > $null

            if (-not ((gi $link -ea ignore).linktarget)) {
                # Copy instead, e.g. on Windows without the privilege to create
                # symlinks. A link target is relative to the directory holding
                # the link, not to the current one.
                $target_path = if ([io.path]::isPathRooted($target)) {
                    $target
                } else {
                    join-path $link_dir $target
                }

                cpi -force $target_path $link
            }
        }

        $zip.dispose()

        # Update status database.

        foreach ($control in $control_entries) {
            $exists = $false

            $status_entry = [ordered]@{}

            $status_entry.Package = $pkg

            if (-not $control.Feature) {
                $status_entry.Version = $version

                if ($revision) {
                    $status_entry['Port-Version'] = $revision
                }
            }
            else {
                $status_entry.Feature = $control.feature
            }

            $status_entry.Depends         = $control.depends
            $status_entry.Architecture    = $triplet
            $status_entry['Multi-Arch']   = 'same'
            $status_entry.Description     = $control.description
            $status_entry.Type            = 'Port'
            $status_entry.Status          = 'install ok installed'

            $status_entries = &{
                # A feature of '' and no feature at all both mean the main
                # entry, and one of each compares unequal -- which appended a
                # second `Package: wxwidgets` / `Architecture: arm64-android`
                # beside the one already there, and two of those is a status
                # database vcpkg will not parse: it stops at
                # statusparagraphs.cpp with an internal error and no detail.
                $control_feature = if ($control.feature) { $control.feature } else { '' }

                foreach ($status in $status_entries) {
                    $status_feature = if ($status.feature) { $status.feature } else { '' }

                    if ($status.package -eq $pkg -and $status.architecture -eq $triplet -and $status_feature -eq $control_feature) {
                        $exists = $true
                        
                        if (-not $revision) {
                            $status.remove('Port-Version')
                        }

                        @($status.keys) | %{
                            if ($status_entry.contains($_)) {
                                $status[$_] = $status_entry[$_]
                            }
                        }

                        @($status_entry.keys) | ?{ -not $status.contains($_) } | %{
                            $status[$_] = $status_entry[$_]
                        }
                    }

                    $status
                }

                if (-not $exists) {
                    $status_entry
                }
            }

            write_status_file $status_entries
        }

        popd

        'done.'
    }
}

function common_prefix($a, $b) {
    for ($i = 0; $i -lt $a.length -and $i -lt $b.length -and $a[$i] -eq $b[$i]; $i++) {}
    $a.substring(0, $i)
}

function ListVcpkgPorts([string]$pattern) {
    if (-not $pattern.length) { $pattern = '' }

    $installed = read_status_file | ?{ $_.status -eq 'install ok installed' }

    $installed_cores = @{}
    $installed | ?{ -not $_.feature } | %{
        $installed_cores["$($_.package):$($_.architecture)"] = $true
    }

    $status_entries = $installed `
        | ?{ $_.package -match $pattern } `
        | ?{ -not $_.feature -or $installed_cores["$($_.package):$($_.architecture)"] } `
        | sort-object { $_.package,$_.feature,$_.architecture }

#    for ($i = 0; $i -lt $status_entries.length - 1; $i++) {
#        $prefix = common_prefix $status_entries[$i].package $status_entries[$i + 1].package
#    }

    foreach ($status in $status_entries) {
        $name_column = if (-not $status.feature.length) {
            '{0}:{1}'      -f $status.package,$status.architecture
        }
        else {
            '{0}[{1}]:{2}' -f $status.package,$status.feature,$status.architecture
        }

        $version_column = $status.version

        if ($status.contains('Port-Version')) {
            $version_column += '#' + $status['Port-Version']
        }

        $description_column = $status.description

        if ($name_column.length -gt 50) {
            $name_column = $name_column.substring(0, 47) + '...'
        }

        if ($version_column.length -gt 20) {
            $version_column = $version_column.substring(0, 17) + '...'
        }

        if ($description_column.length -gt 51) {
            $description_column = $description_column.substring(0, 48) + '...'
        }

        '{0,-50}{1,-20}{2}' -f $name_column, $version_column, $description_column
    }
}

set-alias vcpkg-rmpkg            RemoveVcpkgPkg
set-alias vcpkg-mkpkg            WriteVcpkgPkgZip
set-alias vcpkg-instpkg          InstallVcpkgPkgZip
set-alias vcpkg-list             ListVcpkgPorts
set-alias vcpkg-listmissing      ListMissingDepsInZipsDir
set-alias vcpkg-pruneincomplete  PruneIncompleteZips
set-alias vcpkg-listdeps         VcpkgListDeps
set-alias vcpkg-listhostdeps     VcpkgListHostDeps

export-modulemember -alias    vcpkg-mkpkg,      vcpkg-instpkg,      vcpkg-rmpkg,    vcpkg-list,     vcpkg-listmissing,       vcpkg-pruneincomplete,  vcpkg-listdeps, vcpkg-listhostdeps `
                    -function WriteVcpkgPkgZip, InstallVcpkgPkgZip, RemoveVcpkgPkg, ListVcpkgPorts, ListMissingDepsInZipsDir, PruneIncompleteZips, VcpkgListDeps, VcpkgListHostDeps
