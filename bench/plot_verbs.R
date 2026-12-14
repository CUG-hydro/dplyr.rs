# Run from the repository root: Rscript bench/plot_verbs.R [--paper | --figures]
library(ggplot2)
library(xml2)

args <- commandArgs(trailingOnly = TRUE)
figures <- "--figures" %in% args
paper <- figures || "--paper" %in% args
colours <- c("R dplyr" = "#2169AE", "TidierData.jl" = "#CB3C33",
             "TableAlgebra.jl (default)" = "#00785E", "TableAlgebra.jl (pure Julia)" = "#8346B5")
if (paper) colours <- append(colours, c("DataFramesMeta.jl" = "#A86D00"), after = 2L)
engine_codes <- c("r", "tidier", "meta", "dplyr", "pure")
if (figures) {
  colours["TableAlgebra.jl (default)"] <- "#7B8187"
  order <- c(1L, 3L, 2L, 4L, 5L)
  colours <- c(colours[order], "dplyr-rs" = "#00785E")
  names(colours)[2] <- "DFMeta.jl"
  engine_codes <- c(engine_codes[order], "rust")
}
phases <- c("First execution", "Repeated execution")

# Read the published table so the figure has no separate copy of the timings.
read_timings <- function(lines, heading) {
  start <- which(lines == heading)
  stopifnot(length(start) == 1L)
  section <- tail(lines, -start)
  end <- match(TRUE, startsWith(section, "## "), nomatch = length(section) + 1L)
  rows <- grep("^\\|[^|]*`", head(section, end - 1L), value = TRUE)
  cells <- do.call(rbind, strsplit(rows, "|", fixed = TRUE))
  verbs <- sub(".*`([^`]+)`.*", "\\1", cells[, 2])
  stopifnot(length(verbs) > 0L, !anyDuplicated(verbs))

  engine_timings <- function(i) {
    times <- read.table(
      text = cells[, i + 2L], sep = "/", col.names = c("first", "warm", "rss")
    )
    data.frame(
      task = factor(rep(verbs, each = 2), levels = verbs),
      engine = factor(names(colours)[i], levels = names(colours)),
      phase = factor(rep(phases, length(verbs)), levels = phases),
      ms = as.vector(rbind(times$first, times$warm))
    )
  }
  data <- do.call(rbind, lapply(seq_along(colours), engine_timings))
  stopifnot(all(is.finite(data$ms)), all(data$ms > 0))
  data
}

slow_queries <- function(data) {
  peers <- subset(data, engine == "R dplyr" |
                    (phase == "Repeated execution" & engine %in% c("TidierData.jl", "DataFramesMeta.jl")))
  ref <- aggregate(ms ~ task + phase, peers, min)
  times <- merge(
    subset(data, startsWith(as.character(engine), "TableAlgebra.jl")), ref,
    by = c("task", "phase"), suffixes = c("", "_ref")
  )
  subset(times, ifelse(phase == "First execution", ms >= 10 * ms_ref, ms > ms_ref))
}

# Embed vector symbols so the data and legend use identical, scalable icons.
add_symbols <- function(defs) {
  r <- xml_root(read_xml(file.path(R.home("doc"), "html", "Rlogo.svg")))
  xml_name(r) <- "symbol"
  xml_attr(r, "id") <- "r-logo"
  for (attr in c("width", "height", "preserveAspectRatio")) xml_attr(r, attr) <- NULL

  # svglite's path rule overrides the logo's fill presentation attributes.
  for (path in xml_find_all(r, "./d1:path", xml_ns(r))) {
    xml_attr(path, "style") <- paste0("fill:", xml_attr(path, "fill"), ";stroke:none")
    xml_attr(path, "fill") <- NULL
  }
  xml_add_child(r, "desc", paste(
    "R logo © 2015–2016 The R Foundation, CC BY-SA 4.0",
    "(https://creativecommons.org/licenses/by-sa/4.0/)."
  ))
  xml_add_child(defs, r)

  dots <- sprintf("M%sa5 5 0 1 0 10 0a5 5 0 1 0 -10 0", c("7 5.5", "1 16", "13 16"))
  julia <- read_xml(
    '<symbol xmlns="http://www.w3.org/2000/svg" id="julia-dots" viewBox="0 0 24 22"/>'
  )
  xml_add_child(
    julia, "path", style = "fill:inherit;stroke:none", d = paste(dots, collapse = " ")
  )
  xml_add_child(defs, julia)
  if (figures) {
    rust <- xml_root(read_xml("assets/rust-logo.svg"))
    xml_name(rust) <- "symbol"
    xml_attr(rust, "id") <- "rust"
    xml_attr(rust, "color") <- colours[["dplyr-rs"]]
    xml_add_child(defs, rust)
  }
}

# The README reserves one inch per label, plus the y axis and legend.
write_plot <- function(figure, path, n_tasks, width = n_tasks + 3.5, height = 7.5) {
  svg <- svglite::stringSVG(print(figure), width = width, height = height, bg = "white")
  doc <- read_xml(as.character(svg))
  ns <- xml_ns(doc)
  defs <- xml_find_first(doc, ".//d1:defs", ns)
  stopifnot(!inherits(defs, "xml_missing"))
  add_symbols(defs)

  for (engine in names(colours)) {
    colour <- colours[[engine]]
    size <- if (!paper) 14 else if (figures && engine == "TableAlgebra.jl (pure Julia)") 11 else 8.5
    symbol <- switch(engine, "R dplyr" = "#r-logo", "dplyr-rs" = "#rust", "#julia-dots")
    selector <- sprintf(".//d1:circle[contains(@style, 'fill: %s;')]", colour)
    points <- xml_find_all(doc, selector, ns)
    stopifnot(length(points) == 2L * n_tasks + 1L)  # Two panels and one legend key.
    for (p in points) {
      x <- as.numeric(xml_attr(p, "cx")) - size / 2
      y <- as.numeric(xml_attr(p, "cy")) - size / 2
      xml_name(p) <- "use"
      attrs <- c(x = x, y = y, width = size, height = size, fill = colour, `xlink:href` = symbol)
      xml_set_attrs(p, attrs, ns = ns)
    }
  }
  write_xml(doc, path)
}

if (paper) {
  # Figure 4 and the manuscript tables share one measurement snapshot.
  queries <- read.csv("paper/data/queries.csv")
  stopifnot(nrow(queries) == 16L, !anyDuplicated(queries$case))
  if (figures) {
    rust <- read.csv("paper/results/queries_rs.csv")
    stopifnot(identical(unique(rust$case), queries$case))
    for (phase in c("first", "warm")) {
      rows <- rust[rust$phase == phase, ]
      samples <- split(rows$ms, rows$case)
      queries[[paste0("rust_", phase)]] <- vapply(samples[queries$case], median, numeric(1))
    }
  }
  data <- expand.grid(task = queries$case, engine = names(colours), phase = phases)
  columns <- outer(engine_codes, c("first", "warm"), paste, sep = "_")
  data$ms <- unlist(queries[as.vector(columns)], use.names = FALSE)
  stopifnot(all(is.finite(data$ms)), all(data$ms > 0))
  n_single <- 11L
} else {
  lines <- readLines("bench/README.md", encoding = "UTF-8")
  single <- read_timings(lines, "## 表操作：10 万行四种执行方式对照")
  workflows <- read_timings(lines, "## 组合查询：文档案例与 Huber 回归")
  n_single <- nlevels(single$task)
  stopifnot(n_single == 11L, nlevels(workflows$task) == 5L)
  data <- rbind(single, workflows)
}
# Center each set of markers on its operation.
offset <- if (figures) 0.15 else if (paper) 0.2 else 0.23
data$x <- as.integer(data$task) + offset * (as.integer(data$engine) - (length(colours) + 1) / 2)
verbs <- levels(data$task)
flags <- if (!figures) slow_queries(data) else data[FALSE, ]
figure <- ggplot(data, aes(x, ms, colour = engine)) +
  geom_vline(xintercept = n_single + 0.5, linetype = "dashed", colour = "grey50") +
  geom_point(size = 4) +
  geom_point(
    data = flags, shape = 0, size = if (paper) 3.6 else 5.6, stroke = 1,
    colour = "#C52227", show.legend = FALSE
  ) +
  facet_wrap(~phase, ncol = 1, scales = "free_y", axes = "all_x") +
  scale_x_continuous(
    breaks = seq_along(verbs), labels = verbs, limits = c(0.5, length(verbs) + 0.5),
    expand = expansion(mult = 0)
  ) +
  scale_y_log10(
    breaks = if (figures) 10^(-3:5) else scales::breaks_log(n = 5),
    labels = if (figures) scales::label_number(big.mark = ",", trim = TRUE, drop0trailing = TRUE) else scales::label_number(big.mark = ","),
    minor_breaks = scales::minor_breaks_log(detail = 5),
    expand = expansion(mult = 0.09)
  ) +
  scale_colour_manual(values = colours) +
  labs(
    title = "Single verbs (left) and workflows (right)",
    subtitle = paste(
      "Lower is faster (log scale). Red boxes flag either TableAlgebra.jl mode:",
      "first ≥ 10× R dplyr time, or repeated slower than R dplyr or TidierData.jl."
    ),
    x = "Operation", y = "Median elapsed time (ms)", colour = "Implementation",
    caption = paste(
      "Apple M5 Max · 1 thread · Single verbs: 100,000 rows, 3 fresh processes / 21 repeated runs",
      "Workflows: 5 fresh processes / 41 repeated runs · real data: 87 characters or 20,778 storm observations",
      "Huber regression: 365,000 synthetic store-day observations", sep = "\n"
    )
  ) +
  theme_bw(base_size = 14) +
  theme(
    plot.title = element_text(face = "bold"),
    strip.background = element_blank(),
    strip.text = element_text(face = "bold", hjust = 0),
    panel.grid.minor = element_line(colour = "grey94"),
    axis.text = element_text(colour = "grey20"),
    legend.title = element_text(face = "bold"),
    plot.caption = element_text(hjust = 0)
  )

if (paper) {
  figure <- figure +
    labs(title = NULL, subtitle = NULL, caption = NULL, x = NULL, colour = NULL) +
    theme(
      legend.position = "top",
      legend.margin = margin(),
      legend.box.spacing = grid::unit(2, "pt"),
      legend.text = element_text(size = if (figures) 12 else 13),
      strip.text = element_text(size = 14),
      # Separate tasks without splitting the markers within each task.
      panel.grid.major.x = element_blank(),
      panel.grid.minor.x = element_line(colour = "grey85"),
      axis.text = element_text(size = 13),
      axis.text.x = element_text(angle = 45, hjust = 1)
    )
  path <- if (figures) "paper/figures-queries.svg" else "paper/verbs.svg"
  write_plot(figure, path, length(verbs), width = 10.5, height = 8.3)
} else {
  figure <- figure + theme(
    legend.position = "top", legend.title = element_blank(),
    legend.text = element_text(size = 14), legend.margin = margin(0, 0, 2, 0),
    panel.grid.major.x = element_blank(), panel.grid.minor.x = element_line(colour = "grey85")
  )
  write_plot(figure, "bench/verbs.svg", length(verbs), height = 8)
}
