data:extend({
  {
    type = "int-setting",
    name = "factorio-dashboard-update-interval",
    setting_type = "runtime-global",
    default_value = 5,
    minimum_value = 1,
    maximum_value = 60,
    order = "a",
  },
  {
    type = "bool-setting",
    name = "factorio-dashboard-machine-status",
    setting_type = "runtime-global",
    default_value = true,
    order = "b",
  },
})
