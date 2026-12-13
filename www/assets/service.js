

/* formatString('You have {0} cars and {1} bikes', 'two', 'three')
 * returns 'You have two cars and three bikes'
*/
const formatString = (str, ...params) => {
    for (let i = 0; i < params.length; i++) {
        var reg = new RegExp("\\{" + i + "\\}", "gm");
        str = str.replace(reg, params[i]);
    }
    return str;
};

const details=`
<tr id="details"><td colspan=3>
<table class="table themebg"><tbody>
  <tr><td>Registered:</td><td>{0}</td></tr>
  <tr><td>Last Access:</td><td>{1}</td></tr>
  <tr><td>Details:</td><td>{2}</td></tr>
  <tr><td>Key:</td><td>{3}</td></tr>
  {4}
</tbody></table>
<div class="d-flex flex-wrap justify-content-center">{5}</div>
</td></tr>
`;


const detailsRC=`
<tr id="details"><td colspan=3>
<table class="table themebg"><tbody>
  <tr><td>Registered:</td><td>{0}</td></tr>
  <tr><td>Last Access:</td><td>{1}</td></tr>
  <tr><td>Details:</td><td>{2}</td></tr>
  <tr><td>Key:</td><td>{3}</td></tr>
  <tr><td>Active RC Name:</td><td style="word-break: break-all">{4}</td></tr>
  <tr><td>RC Active:</td><td>{5}</td></tr>
  <tr><td>RC Last Connection:</td><td>{6}</td></tr>
  <tr><td>RC Active Conns:</td><td>{7}</td></tr>
  {8}
</tbody></table>
<div class="d-flex flex-wrap justify-content-center">{9}</div>
</td></tr>
`;

const editrname=`
  <tr>
   <td>RC Name:</td>
   <td><input type="text" style="min-width:250px" placeholder="Set a name or get a random URL" value="{0}"/><button data-action="save" style="margin-left:1em" type="button" class="btn btn-primary">Save</button></td>
  </tr>
`;
const rname=`<tr><td>RC Name:</td><td>{0}</td></tr>`;

function deviceActions(rsp) {
    if (!rsp.canrem || !addRemoveButton) return "";
    const archive = '<button type="button" class="btn btn-primary" data-action="archive">Archive until reconnect</button> ';
    return (rsp.canarchive ? archive : "") +
        '<button type="button" class="btn btn-danger" data-action="delete">Delete permanently</button>';
}

$(function() {
  function etoast(msg) {
    portalToast.error(msg);
  };
  function insertRname(set,name) {
    if(set)
      return formatString(editrname,name ? name : "");
    else
      return formatString(rname,name ? name : "'Random URL'");
  };
    if(typeof addRemoveButton == 'undefined') addRemoveButton=false;
    let lastErrowE=null;
    let lastIndex=-1;
    $(".devtab > tr").each(function(index) {
        const trE=$(this);
        let name=$(".name", this).text()
        let up=false;
        $(".info", this).click(function() {
            const arrowE=$("div",this);
            if(lastErrowE) {
                lastErrowE.removeClass("uarrow").addClass("darrow");
                $("#details").remove();
                lastErrowE=null;
                if(lastIndex == index) {
                    lastIndex=-1;
                    return
                }
            }
            $.getJSON("rpc/details.lsp", {name:name}, function(rsp) {
                arrowE.removeClass("darrow").addClass("uarrow");
                lastErrowE=arrowE;
                let setrname = rsp.setrname ? window.location.pathname.includes('manage') : false
                if(rsp.dz)
                {
                    trE.after(formatString(
                        detailsRC,
                        (new Date(rsp.regTime*1000)).toLocaleString(),
                        (new Date(rsp.accessTime*1000)).toLocaleString(),
                        '<span class="device-info"></span>',
                        rsp.dkey ? rsp.dkey : "Hidden",
                        rsp.active ? '<a style="color:red" target="blank" href="https://'+rsp.fqn+'">'+rsp.dz+'</a>' : rsp.fqn,
                        rsp.active ? "Yes" : "No",
                        (new Date(rsp.lastActiveTime*1000)).toLocaleString(),
                        rsp.activeCons,
                        insertRname(setrname,rsp.rname),
                        deviceActions(rsp)
                        ));
                }
                else
                {
                    trE.after(formatString(
                        details,
                        (new Date(rsp.regTime*1000)).toLocaleString(),
                        (new Date(rsp.accessTime*1000)).toLocaleString(),
                        '<span class="device-info"></span>',
                        rsp.dkey ? rsp.dkey : "Hidden",
                        insertRname(setrname,rsp.rname),
                        deviceActions(rsp)));
                }
                trE.next().find(".device-info").text(rsp.info || "Not provided");
                if(setrname) {
                  trE.next().find('button[data-action="save"]').click(function() {
                    $.ajax({url:"rpc/setrname.lsp",type:"POST",dataType:"json",
                      data:{dname:name,rname:$(this).prev("input").val(),csrf:deviceActionCsrf}})
                       .done(function(rsp) {
                         if(rsp.ok) {
                           arrowE.removeClass("uarrow").addClass("darrow");
                           $("#details").remove();
                         }
                         else
                           etoast(rsp.err ? rsp.err : "Operation failed");
                       }).fail(function(xhr) {
                         etoast(xhr.responseJSON && xhr.responseJSON.err ? xhr.responseJSON.err : "Operation failed");
                       });
                  });
                }
                if(rsp.canrem) {
                    trE.next().find('button[data-action="archive"],button[data-action="delete"]').click(function() {
                        const action = this.dataset.action;
                        const message = action === "archive" ?
                            "Archive " + name + " until reconnect? Its name stays reserved. DNS and reverse access can resume after authenticated check-in." :
                            "Permanently delete " + name + "? The device will need fresh enrollment.";
                        if (!window.confirm(message)) return;
                        $.ajax({url:"rpc/deletedevice.lsp",type:"POST",dataType:"json",
                          data:{name:name,csrf:deviceActionCsrf,action:action}})
                          .done(function(rsp) {
                            if(rsp.ok) {
                                if(rsp.warning) window.alert(rsp.warning);
                                location.reload();
                            }
                            else
                              etoast(rsp.err ? rsp.err : "Operation failed");
                          }).fail(function(xhr) {
                            etoast(xhr.responseJSON && xhr.responseJSON.err ? xhr.responseJSON.err : "Operation failed");
                          });
                    });
                }
                up=true;
                lastIndex = index;
            });
        })
    });
});
