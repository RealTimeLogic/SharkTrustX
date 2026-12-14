$(function () {
  "use strict";
  const manage = typeof deviceActionCsrf !== "undefined";
  let active, sequence = 0;
  function collapse() {
    if (active) {
      active.attr("aria-expanded", "false").find(".arrow").removeClass("uarrow").addClass("darrow");
      $("#details").remove();
      active = null;
    }
  }
  function error(xhr) {
    portalToast.error(xhr.responseJSON?.err || "Unable to complete the request.");
  }
  function post(url, fields, done) {
    return $.ajax({url, type: "POST", dataType: "json", data: {...fields, csrf: deviceActionCsrf}})
      .done(rsp => {
        if (rsp.ok) done(rsp);
        else portalToast.error(rsp.err || "Unable to update the device.");
      }).fail(error);
  }
  function show(row, name, rsp) {
    const cell = $("<td>").attr("colspan", row.children().length);
    const details = $('<tr id="details" class="device-details">').append(cell);
    const facts = $('<div class="device-facts">').appendTo(cell);
    const date = value => new Date(value * 1000).toLocaleString();
    function fact(label, value) {
      const field = $('<div class="device-field">').appendTo(facts);
      field.append($("<strong>").text(label));
      if (value instanceof $) field.append(value);
      else field.append(document.createTextNode(String(value)));
    }
    fact("Registered", date(rsp.regTime));
    fact("Last contact", date(rsp.accessTime));
    fact("Details", rsp.info || "Not provided");
    if (rsp.dkey) {
      fact("Device key", $("<details>").append($("<summary>").text("Show key"), $("<code>").text(rsp.dkey)));
    }
    if (rsp.dz) {
      const link = $("<a>").attr({target: "_blank", rel: "noopener", href: "https://" + rsp.fqn}).text(rsp.fqn);
      fact("Reverse address", rsp.active ? link : rsp.fqn);
      fact("Reverse connection", rsp.active ? "Active" : "Offline");
      fact("Last connection", date(rsp.lastActiveTime));
      fact("Active connections", rsp.activeCons);
    }
    if (manage && rsp.setrname) {
      const editor = $('<div class="device-editor">').appendTo(cell);
      const input = $('<input id="reverse-name" type="text" placeholder="Leave blank for a random URL">').val(rsp.rname || "");
      const save = $('<button type="button" data-action="save" class="btn btn-primary">Save</button>');
      editor.append($('<label for="reverse-name">Reverse name</label>'), input, save);
      save.on("click", () => post("rpc/setrname.lsp", {dname: name, rname: input.val()}, () => {
        if (details[0].isConnected) collapse();
      }));
    } else {
      fact("Reverse name", rsp.rname || "Random URL");
    }
    if (manage && rsp.canrem) {
      const actions = $('<div class="device-actions">').appendTo(cell);
      actions.append($("<small>").text(rsp.archived ? "Archived until authenticated check-in." :
        rsp.canarchive ? "Archiving reserves the name. The device returns automatically on authenticated check-in." :
        "Legacy device. Archiving requires an individual device credential."));
      if (rsp.canarchive) actions.append('<button type="button" class="btn btn-primary" data-action="archive">Archive until reconnect</button>');
      actions.append('<button type="button" class="btn device-delete" data-action="delete">Delete permanently</button>');
      actions.on("click", "button", async function () {
        const action = this.dataset.action;
        const archive = action === "archive";
        const title = archive ? "Archive " + name + "?" : "Permanently delete " + name + "?";
        const message = archive ?
          "The name stays reserved. DNS and reverse access can resume when the device checks in with its saved credential." :
          "This removes the registration and access assignments. It cannot be undone. The device must enroll again.";
        if (!await deviceActionDialog(title, message, action)) return;
        const buttons = actions.find("button").prop("disabled", true);
        post("rpc/deletedevice.lsp", {name, action}, async result => {
          if (result.warning) await deviceActionDialog("DNS refresh delayed", result.warning);
          location.reload();
        }).always(() => buttons.prop("disabled", false));
      });
    }
    row.after(details);
  }
  $(".devtab .info").on("click", function () {
    const ticket = ++sequence;
    const same = active && active[0] === this;
    collapse();
    if (same) return;
    active = $(this);
    const row = active.closest("tr"), name = row.find(".name").text();
    $.getJSON("rpc/details.lsp", {name}, rsp => {
      if (ticket !== sequence) return;
      active.attr("aria-expanded", "true").find(".arrow").removeClass("darrow").addClass("uarrow");
      show(row, name, rsp);
    }).fail(xhr => {
      if (ticket === sequence) { collapse(); error(xhr); }
    });
  });
});
