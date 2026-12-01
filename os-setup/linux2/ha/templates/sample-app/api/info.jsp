<%@ page contentType="application/json; charset=UTF-8" pageEncoding="UTF-8" session="true" %><%
    // HA 동작 확인 API - 어느 VM/컨테이너가 응답했는지 + 세션 카운터
    Integer count = (Integer) session.getAttribute("count");
    count = (count == null) ? 1 : count + 1;
    session.setAttribute("count", count);   // Integer 는 Serializable -> 다른 노드로 복제됨

    String host = java.net.InetAddress.getLocalHost().getHostName();
    response.setHeader("Cache-Control", "no-store");
%>{"service":"@@SERVICE@@","instance":"@@INSTANCE@@","node":"VM@@NODE_ID@@","host":"<%= host %>","nodeIp":"@@NODE_IP@@","port":<%= request.getLocalPort() %>,"sessionId":"<%= session.getId() %>","count":<%= count %>,"time":"<%= new java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss").format(new java.util.Date()) %>"}
