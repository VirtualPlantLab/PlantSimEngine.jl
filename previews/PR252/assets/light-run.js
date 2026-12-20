// The plot covers one square metre. Each plant has three leaves.
export function simulate(models, day, k) {
  const { masses, thermal, sample, flux, hourly_flux } = day;
  const areas = [models.plant_area(...masses.slice(0, 3)), models.plant_area(...masses.slice(3))];
  const choices = [models.thermal_lai(thermal), models.plot_lai(...areas), sample];
  const results = choices.map(lai => {
    const sparse = 0.4 * lai;
    const dense = 1.6 * lai;
    const daily = models.absorbed(lai, flux, k, 86400);
    const hourly = hourly_flux.map(f => models.absorbed(lai, f, k, 3600));
    const patchy = hourly_flux.map(f =>
      (models.absorbed(sparse, f, k, 3600) + models.absorbed(dense, f, k, 3600)) / 2
    );
    return { lai, sparse, dense, daily, hourly, patchy };
  });
  return { areas, results };
}

// A cached module may predate the current Julia examples. Only enable live
// controls if it reproduces the reference simulations, including hourly light.
export function matchesReference(models, day) {
  const { areas, results } = simulate(models, day, 0.6);
  const close = (x, y) => Math.abs(x - y) < 1e-10;
  const sameSeries = (a, b) => a.length === b.length && a.every((v, i) => close(v, b[i]));
  return sameSeries(areas, day.areas) && results.every((r, i) => {
    const ref = day.results[i];
    return close(r.lai, ref.lai) && close(r.daily, ref.daily) &&
      sameSeries(r.hourly, ref.hourly) && sameSeries(r.patchy, ref.patchy);
  });
}
