# Prints the build closure of the formulae listed in ARGV[0], dependencies first:
#   name|pkg_version|official_bottle(0/1)|deps needed to build it (space separated)
# Skips test-only and optional deps. A dep can be tagged both :build and :test
# (curl's pkgconf), and that one is still needed to build.
def wanted?(dep)
  !dep.optional? && (dep.build? || !dep.test?)
end

def runtime_closure(f, seen = {})
  f.deps.each do |d|
    next if !wanted?(d) || d.build?
    df = d.to_formula
    next if seen[df.full_name]
    seen[df.full_name] = df
    runtime_closure(df, seen)
  end
  seen
end

def build_needs(f)
  needs = {}
  f.deps.each do |d|
    next unless wanted?(d)
    df = d.to_formula
    needs[df.full_name] = df
    needs.merge!(runtime_closure(df))
  end
  needs
end

order = []
state = {}
visit = lambda do |f|
  return if state[f.full_name] == :done
  raise "dependency cycle at #{f.full_name}" if state[f.full_name] == :visiting
  state[f.full_name] = :visiting
  # A formula with an official bottle is poured, never built, so only its
  # runtime dependencies matter.
  (f.bottled? ? runtime_closure(f) : build_needs(f)).each_value { |df| visit.call(df) }
  state[f.full_name] = :done
  order << f
end

File.readlines(ARGV.fetch(0)).map(&:strip).reject { |l| l.empty? || l.start_with?("#") }.each do |name|
  visit.call(Formula[name])
end

order.each do |f|
  official = f.bottled? ? 1 : 0
  puts [f.full_name, f.pkg_version.to_s, official, build_needs(f).keys.join(" ")].join("|")
end
